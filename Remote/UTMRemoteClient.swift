//
// Copyright © 2024 osy. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import Foundation
import Network
import SwiftConnect

#if !WITH_SERVER // the server, in the same app on a Mac, declares it too
let service = "_utm_server._tcp"
#endif

actor UTMRemoteClient {
    /// How long a Mac that also has a relay gets to answer directly, before its relay is used instead.
    private static let directTimeoutSeconds: UInt64 = 5

    let state: State
    private let keyManager = UTMRemoteKeyManager(forClient: true)
    private let connectionQueue = DispatchQueue(label: "UTM Remote Client Connection")
    private var local: Local

    private var scanTask: Task<Void, Never>?
    private var isWaitingToScanAgain = false

    private(set) var server: Remote!
    /// The server as it was given for the connection in use, password included, to connect to it again.
    private var connectedServer: State.SavedServer?
    /// Counts the times the user left a Mac. An attempt to connect made before must neither take the
    /// user back there nor report its failure, perhaps on another Mac's list.
    private var departures = 0
    #if DEBUG
    private var testConnectOverride: ((State.SavedServer) async throws -> Remote)?

    func setConnectOverrideForTesting(_ handler: ((State.SavedServer) async throws -> Remote)?) {
        testConnectOverride = handler
    }
    #endif

    nonisolated var fingerprint: [UInt8] {
        keyManager.fingerprint ?? []
    }

    @MainActor
    init(data: UTMRemoteData) {
        self.state = State()
        self.local = Local(data: data)
    }

    /// Looks for servers on the local network until stopped; does nothing if it already is.
    ///
    /// The browser fails when its connection to the system's DNS service breaks, as it does after the
    /// app has been in the background. That is not the user's to fix, so the browser is started again,
    /// after a pause that grows while it keeps failing, and a toast says so once. A refused local
    /// network permission, which only the user can change, gets an alert, once it is refused again:
    /// the first browse is also when the system asks for it.
    func startScanning() async {
        guard scanTask == nil else {
            return
        }
        scanTask = Task {
            var failures = 0
            var denials = 0
            while !Task.isCancelled {
                let started = Date()
                var isDenied = false
                do {
                    for try await results in Connection.browse(forServiceType: service) {
                        denials = 0
                        await state.setLocalNetworkDenied(false)
                        await didFindResults(results)
                    }
                    return
                } catch Connection.ConnectionError.localNetworkDenied {
                    isDenied = true
                } catch {
                    logger.debug("Local network discovery failed: \(error)")
                }
                if Date().timeIntervalSince(started) > 30 {
                    failures = 0
                }
                failures += 1
                if isDenied {
                    denials += 1
                    if denials > 1 {
                        await state.setLocalNetworkDenied(true)
                    }
                } else if failures == 1 {
                    await state.showToast(NSLocalizedString("Searching the local network was interrupted. Trying again…", comment: "UTMRemoteClient"))
                }
                isWaitingToScanAgain = true
                defer {
                    isWaitingToScanAgain = false
                }
                do {
                    try await Task.sleep(nanoseconds: UInt64(min(30, 1 << min(failures - 1, 5))) * NSEC_PER_SEC)
                } catch {
                    return
                }
            }
        }
        await MainActor.run {
            state.isScanning = true
        }
    }

    func stopScanning() async {
        scanTask?.cancel()
        scanTask = nil
        isWaitingToScanAgain = false
        await MainActor.run {
            state.isScanning = false
        }
    }

    func refresh() async {
        await stopScanning()
        await startScanning()
    }

    /// When the app is active again: looks again at once if the last browser failed, instead of
    /// waiting out the pause before the next one.
    func resumeScanning() async {
        if isWaitingToScanAgain {
            await refresh()
        } else {
            await startScanning()
        }
    }

    func didFindResults(_ results: Set<NWBrowser.Result>) async {
        let servers = results.compactMap { result in
            let model: String?
            if case .bonjour(let txtRecord) = result.metadata,
                case .string(let value) = txtRecord.getEntry(for: "Model") {
                model = value
            } else {
                model = nil
            }
            switch result.endpoint {
            case .service(let name, _, _, _):
                return State.DiscoveredServer(hostname: result.endpoint.debugDescription, model: model, name: name, endpoint: result.endpoint)
            default:
                return nil
            }
        }
        await state.updateFoundServers(servers)
    }

    func connect(_ server: State.SavedServer) async throws {
        #if DEBUG
        if let testConnectOverride = testConnectOverride {
            let remote = try await testConnectOverride(server)
            let previous: Remote? = self.server
            self.server = remote
            connectedServer = server
            previous?.close()
            await state.setConnected(true)
            return
        }
        #endif
        let departures = self.departures
        var isSuccessful = false
        try await keyManager.load()
        let errorHandler: Connection.ErrorCallback = { connection, error in
            Task {
                await self.connectionDidFail(connection.connection)
            }
        }
        var isRelayed = server.isReachedThroughRelay
        let connection: Connection
        if isRelayed {
            connection = try await connectThroughRelay(server, errorHandler: errorHandler)
        } else if server.isRelayed, let endpoint = server.directEndpoint {
            do {
                connection = try await connectDirectly(to: endpoint, timeoutSeconds: Self.directTimeoutSeconds, errorHandler: errorHandler)
            } catch where !Task.isCancelled {
                // the Mac is not reachable directly, as on a network that keeps devices apart
                logger.debug("Direct connection failed, connecting through the relay: \(error)")
                connection = try await connectThroughRelay(server, errorHandler: errorHandler)
                isRelayed = true
            }
        } else {
            let endpoint = server.directEndpoint ?? NWEndpoint.hostPort(host: .init(server.hostname), port: .init(integerLiteral: UInt16(server.port ?? 0)))
            connection = try await Connection(endpoint: endpoint, connectionQueue: connectionQueue, identity: keyManager.identity, errorHandler: errorHandler)
        }
        defer {
            if !isSuccessful {
                connection.close()
            }
        }
        guard let host = connection.connection.currentPath?.remoteEndpoint?.hostname else {
            throw ConnectionError.cannotDetermineHost
        }
        guard let fingerprint = UTMRemoteRelaySession.session(of: connection.connection)?.peerFingerprint ?? connection.peerCertificateChain.first?.fingerprint() else {
            throw ConnectionError.cannotFindFingerprint
        }
        if server.fingerprint.isEmpty {
            throw ConnectionError.fingerprintUntrusted(fingerprint)
        } else if server.fingerprint != fingerprint {
            throw ConnectionError.fingerprintMismatch(fingerprint)
        }
        try Task.checkCancellation()
        let connectionLocal = Local(data: local.data)
        let peer = UTMRemotePeer(connection: connection, localInterface: connectionLocal)
        let remote = Remote(peer: peer, connection: connection.connection, host: host, isRelayed: isRelayed)
        connectionLocal.server = remote
        let (isAuthenticated, device) = try await remote.handshake(password: server.password)
        if !isAuthenticated {
            if server.password == nil {
                throw ConnectionError.passwordRequired
            } else {
                throw ConnectionError.passwordInvalid
            }
        }
        guard departures == self.departures else {
            // the user left the Mac while this connected
            throw CancellationError()
        }
        // a connection made again replaces one that failed, or that stopped answering
        let previous: Remote? = self.server
        self.server = remote
        connectedServer = server
        previous?.close()
        var server = server
        await state.setConnected(true)
        if !server.shouldSavePassword {
            server.password = nil
        }
        if server.name.isEmpty {
            server.name = server.hostname
        }
        server.lastSeen = Date()
        server.model = device.model
        await state.save(server: server)
        isSuccessful = true
    }

    /// Connects to the Mac again, as its connection failed or stopped answering. When that fails too,
    /// the client is disconnected and says why.
    /// - Parameter isForced: Tries again at once, when the reconnect under way waits for its next attempt.
    func reconnect(isForced: Bool = false) async {
        guard let server = connectedServer else {
            return
        }
        let departures = self.departures
        do {
            try await local.data.reconnect(to: server, isForced: isForced)
        } catch {
            guard departures == self.departures else {
                // the user left the Mac meanwhile, which stopped this
                return
            }
            await state.setConnected(false)
            #if os(macOS)
            // the Mac's list and windows of the other Mac's virtual machines go, and the main window says why
            await local.data.connectionDidFail(error)
            #else
            await state.showErrorAlert(error.localizedDescription)
            #endif
        }
    }

    /// Leaves the Mac for the list of servers: the connection closes and is not made again. It stays
    /// as `server`, closed, where requests fail at once.
    func disconnect() async {
        departures += 1
        connectedServer = nil
        server?.close()
        await state.setConnected(false)
    }

    /// Only a failure of the connection in use matters: one it replaced can still fail later.
    private func connectionDidFail(_ connection: NWConnection) async {
        guard let current = server, current.uses(connection) else {
            return
        }
        await reconnect()
    }
}

extension UTMRemoteClient {
    /// The Mac did not answer a direct connection in time.
    private struct DirectConnectionTimedOut: Error {}

    /// Connects straight to the Mac, giving up after `timeoutSeconds`: a connection to a Mac that cannot be reached
    /// waits for the network to change instead of failing.
    private func connectDirectly(to endpoint: NWEndpoint, timeoutSeconds: UInt64, errorHandler: @escaping Connection.ErrorCallback) async throws -> Connection {
        let connectionQueue = connectionQueue
        let identity: SecIdentity = keyManager.identity
        return try await withThrowingTaskGroup(of: Connection.self) { group in
            group.addTask {
                try await Connection(endpoint: endpoint, connectionQueue: connectionQueue, identity: identity, errorHandler: errorHandler)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutSeconds * NSEC_PER_SEC)
                throw DirectConnectionTimedOut()
            }
            defer {
                group.cancelAll()
            }
            return try await group.next()!
        }
    }

    /// Connects through the server's relay. The session handshake checks that the Mac on the other
    /// end has the saved fingerprint, so the relay cannot stand in for it.
    private func connectThroughRelay(_ server: State.SavedServer, errorHandler: @escaping Connection.ErrorCallback) async throws -> Connection {
        guard #available(iOS 15.4, macOS 12.3, *) else {
            throw UTMRemoteRelayError.unsupportedSystem
        }
        let addressText = server.relayAddress ?? ""
        guard let address = UTMRemoteRelayAddress(addressText) else {
            throw UTMRemoteRelayError.invalidAddress(addressText)
        }
        let identity = try UTMRemoteRelayIdentity(keyManager.identity)
        let session = UTMRemoteRelaySession(role: .client(hostFingerprint: server.fingerprint, token: Data((server.relayToken ?? "").utf8)), identity: identity)
        do {
            return try await Connection(connection: session.makeConnection(to: address), connectionQueue: connectionQueue, errorHandler: errorHandler)
        } catch {
            throw session.failure ?? error
        }
    }
}

extension UTMRemoteClient {
    @MainActor
    class State: ObservableObject {
        typealias ServerFingerprint = [UInt8]

        struct DiscoveredServer: Identifiable {
            let hostname: String
            var model: String?
            var name: String
            var endpoint: NWEndpoint

            var id: String {
                hostname
            }
        }

        struct SavedServer: Codable, Identifiable {
            var fingerprint: ServerFingerprint
            var hostname: String
            var port: Int?
            var model: String?
            var name: String
            var lastSeen: Date
            var password: String?
            var endpoint: NWEndpoint?
            var shouldSavePassword: Bool = false
            var relayAddress: String?
            var relayToken: String?
            /// Set when the Mac is reached only through its relay.
            var relayOnly: Bool?

            private enum CodingKeys: String, CodingKey {
                case fingerprint, hostname, port, model, name, lastSeen, password, relayAddress, relayToken, relayOnly
            }

            var id: ServerFingerprint {
                fingerprint
            }

            /// Whether the server can be reached through its relay.
            var isRelayed: Bool {
                relayAddress?.isEmpty == false && relayToken?.isEmpty == false && !fingerprint.isEmpty
            }

            /// Whether the Mac is reached only through its relay, even when it is found on this network: for a
            /// network that does not let devices reach each other.
            var isRelayOnly: Bool {
                get {
                    relayOnly ?? false
                }

                set {
                    relayOnly = newValue ? true : nil
                }
            }

            /// Where the Mac is reached directly: where it was found on this network, or the host and port
            /// given for it. None when it is reached only through its relay.
            var directEndpoint: NWEndpoint? {
                if isRelayOnly && isRelayed {
                    return nil
                }
                if let endpoint = endpoint {
                    return endpoint
                }
                guard !hostname.isEmpty, let port = port, port > 0, port <= UInt16.max else {
                    return nil
                }
                return .hostPort(host: .init(hostname), port: .init(integerLiteral: UInt16(port)))
            }

            /// Whether a connection goes through the relay from the start. A Mac with a relay that can also be
            /// reached directly is tried directly first, and through its relay when that fails.
            var isReachedThroughRelay: Bool {
                directEndpoint == nil && isRelayed
            }

            var isAvailable: Bool {
                endpoint != nil || (port != nil && port != 0) || isRelayed
            }

            init() {
                self.hostname = ""
                self.name = ""
                self.lastSeen = Date()
                self.fingerprint = []
            }

            init(from discovered: DiscoveredServer) {
                self.hostname = discovered.hostname
                self.model = discovered.model
                self.name = discovered.name
                self.lastSeen = Date()
                self.endpoint = discovered.endpoint
                self.fingerprint = []
            }

            /// Takes the relay settings from a pairing link copied on the Mac, including the
            /// fingerprint to trust: the link comes from the Mac itself, not through the relay.
            mutating func apply(_ pairing: UTMRemoteRelayPairing) {
                fingerprint = pairing.fingerprint
                relayAddress = pairing.address.description
                relayToken = pairing.token
                if name.isEmpty, let pairingName = pairing.name {
                    name = pairingName
                }
            }
        }

        struct AlertMessage: Identifiable {
            let id = UUID()
            let message: String
            /// Whether the alert offers to open Settings, for a problem only the user can fix there.
            var isSettingsOffered = false
        }

        /// A short notice that goes away by itself, for something the app is already handling.
        struct ToastMessage: Identifiable, Equatable {
            let id = UUID()
            let message: String
        }

        @Published var savedServers: [SavedServer] {
            didSet {
                UserDefaults.standard.setValue(try! savedServers.propertyList(), forKey: "TrustedServers")
            }
        }

        @Published var foundServers: [DiscoveredServer] = []

        @Published var isScanning: Bool = false

        /// Set while this app keeps being refused access to the local network, which only the user can allow.
        @Published private(set) var isLocalNetworkDenied: Bool = false

        @Published private(set) var isConnected: Bool = false

        @Published var alertMessage: AlertMessage?

        @Published var toastMessage: ToastMessage?

        init() {
            var _savedServers = Array<SavedServer>()
            if let array = UserDefaults.standard.array(forKey: "TrustedServers") {
                if let servers = try? Array<SavedServer>(fromPropertyList: array) {
                    _savedServers = servers
                }
            }
            self.savedServers = _savedServers
        }

        func showErrorAlert(_ message: String) {
            alertMessage = AlertMessage(message: message)
        }

        func showToast(_ message: String) {
            toastMessage = ToastMessage(message: message)
        }

        /// Records whether the local network is refused, with an alert when it becomes refused.
        func setLocalNetworkDenied(_ isDenied: Bool) {
            guard isLocalNetworkDenied != isDenied else {
                return
            }
            isLocalNetworkDenied = isDenied
            if isDenied {
                alertMessage = AlertMessage(message: Connection.ConnectionError.localNetworkDenied.localizedDescription, isSettingsOffered: true)
            }
        }

        func updateFoundServers(_ servers: [DiscoveredServer]) {
            for idx in savedServers.indices {
                savedServers[idx].endpoint = nil
            }
            foundServers = servers.filter { server in
                if let idx = savedServers.firstIndex(where: { $0.port == nil && $0.hostname == server.hostname }) {
                    savedServers[idx].endpoint = server.endpoint
                    return false
                } else {
                    return true
                }
            }
        }

        func save(server: SavedServer) {
            if let idx = savedServers.firstIndex(where: { $0.fingerprint == server.fingerprint }) {
                // one entry per Mac keeps both ways of reaching it: the local network and the relay
                var merged = server
                let existing = savedServers[idx]
                if merged.hostname.isEmpty {
                    merged.hostname = existing.hostname
                    merged.port = merged.port ?? existing.port
                }
                if merged.relayAddress == nil && merged.relayToken == nil {
                    merged.relayAddress = existing.relayAddress
                    merged.relayToken = existing.relayToken
                }
                savedServers[idx] = merged
            } else {
                savedServers.append(server)
            }
        }

        func delete(server: SavedServer) {
            savedServers.removeAll(where: { $0.fingerprint == server.fingerprint })
        }

        fileprivate func setConnected(_ connected: Bool) {
            isConnected = connected
        }
    }
}

extension UTMRemoteClient {
    class Local: LocalInterface {
        typealias M = UTMRemoteMessageClient

        fileprivate let data: UTMRemoteData
        private let serverLock = NSLock()
        private weak var _server: Remote?

        fileprivate var server: Remote? {
            get {
                serverLock.lock()
                defer {
                    serverLock.unlock()
                }
                return _server
            }
            set {
                serverLock.lock()
                _server = newValue
                serverLock.unlock()
            }
        }

        init(data: UTMRemoteData, server: Remote? = nil) {
            self.data = data
            self._server = server
        }

        #if DEBUG
        func bindServerForTesting(_ server: Remote?) {
            self.server = server
        }
        #endif

        private func activeDisplay(for id: UUID) -> UTMRemoteAppleDisplay? {
            guard let display = UTMRemoteAppleDisplay.display(for: id) else {
                return nil
            }
            if let server = server, display.server !== server {
                return nil
            }
            return display
        }

        func handle(message: M, data: Data) async throws -> Data {
            switch message {
            case .clientHandshake:
                return try await _handshake(parameters: .decode(data)).encode()
            case .listHasChanged:
                return try await _listHasChanged(parameters: .decode(data)).encode()
            case .qemuConfigurationHasChanged:
                return try await _qemuConfigurationHasChanged(parameters: .decode(data)).encode()
            case .mountedDrivesHasChanged:
                return try await _mountedDrivesHasChanged(parameters: .decode(data)).encode()
            case .virtualMachineDidTransition:
                return try await _virtualMachineDidTransition(parameters: .decode(data)).encode()
            case .virtualMachineDidError:
                return try await _virtualMachineDidError(parameters: .decode(data)).encode()
            case .displayFrame:
                // decoding happens off this connection, which only waits for the frame to be queued
                let frame = try M.DisplayFrame.Request.decode(data)
                guard let display = activeDisplay(for: frame.id) else {
                    throw ClientError.displayNotOpen
                }
                display.receive(frame)
                // the reply, SerializableVoid, is empty: it acknowledges the frame
                return Data()
            case .displayDidChangeFormat:
                let request = try M.DisplayDidChangeFormat.Request.decode(data)
                activeDisplay(for: request.id)?.formatDidChange(codec: request.codec, width: request.width, height: request.height)
                return try M.DisplayDidChangeFormat.Reply().encode()
            case .displayDidClose:
                let request = try M.DisplayDidClose.Request.decode(data)
                let currentServer = server
                activeDisplay(for: request.id)?.didClose(
                    reason: request.reason,
                    from: currentServer,
                    orderedSequence: currentServer?.currentOrderedSequence ?? 0
                )
                return try M.DisplayDidClose.Reply().encode()
            case .displayAudio:
                let request = try M.DisplayAudio.Request.decode(data)
                let currentServer = server
                guard let display = activeDisplay(for: request.id) else {
                    throw ClientError.displayNotOpen
                }
                display.receiveAudio(request, from: currentServer)
                // the reply, SerializableVoid, is empty: it acknowledges the sound
                return Data()
            case .displayClipboardDidCopy:
                let request = try M.DisplayClipboardDidCopy.Request.decode(data)
                activeDisplay(for: request.id)?.didCopy(text: request.text, unavailableReason: request.unavailableReason)
                return try M.DisplayClipboardDidCopy.Reply().encode()
            }
        }

        private func _handshake(parameters: M.ClientHandshake.Request) async throws -> M.ClientHandshake.Reply {
            return .init(version: UTMRemoteMessageClient.version, capabilities: .current)
        }

        private func _listHasChanged(parameters: M.ListHasChanged.Request) async throws -> M.ListHasChanged.Reply {
            await data.remoteListHasChanged(
                ids: parameters.ids,
                from: server,
                wireSequence: UTMRemoteIncomingFrame.sequence
            )
            return .init()
        }

        private func _qemuConfigurationHasChanged(parameters: M.QEMUConfigurationHasChanged.Request) async throws -> M.QEMUConfigurationHasChanged.Reply {
            await data.remoteQemuConfigurationHasChanged(id: parameters.id, configuration: parameters.configuration)
            return .init()
        }

        private func _mountedDrivesHasChanged(parameters: M.MountedDrivesHasChanged.Request) async throws -> M.MountedDrivesHasChanged.Reply {
            await data.remoteMountedDrivesHasChanged(id: parameters.id, mountedDrives: parameters.mountedDrives)
            return .init()
        }

        private func _virtualMachineDidTransition(parameters: M.VirtualMachineDidTransition.Request) async throws -> M.VirtualMachineDidTransition.Reply {
            await data.remoteVirtualMachineDidTransition(id: parameters.id, state: parameters.state, isTakeoverAllowed: parameters.isTakeoverAllowed)
            return .init()
        }

        private func _virtualMachineDidError(parameters: M.VirtualMachineDidError.Request) async throws -> M.VirtualMachineDidError.Reply {
            await data.remoteVirtualMachineDidError(id: parameters.id, message: parameters.errorMessage)
            return .init()
        }
    }
}

extension UTMRemoteClient {
    class Remote: @unchecked Sendable, UTMRemoteInputTransport {
        typealias M = UTMRemoteMessageServer
        private let peer: UTMRemotePeer<UTMRemoteMessageClient>
        /// The connection `peer` runs on.
        private let connection: NWConnection
        let host: String
        /// Connected through a relay, where `host` is the relay and the Mac's other ports are unreachable.
        let isRelayed: Bool
        private(set) var capabilities: UTMCapabilities?

        var supportsDisplayKeySequences: Bool {
            capabilities?.contains(.hasDisplayKeySequences) == true
        }
        /// Requests waiting for their replies, which end when the connection is closed here.
        private let requests = PendingRequests()

        /// Whether the connection was closed here.
        var isClosed: Bool {
            requests.isClosed
        }

        var currentOrderedSequence: UInt64 {
            peer.currentOrderedSequence
        }

        init(peer: UTMRemotePeer<UTMRemoteMessageClient>, connection: NWConnection, host: String, isRelayed: Bool = false) {
            self.peer = peer
            self.connection = connection
            self.host = host
            self.isRelayed = isRelayed
        }

        func close() {
            requests.close()
            peer.close()
        }

        /// Sends a request and waits for its reply, until the connection is closed here or the calling task is
        /// cancelled: SwiftConnect waits for as long as the connection reports no error, which one whose other end went
        /// away without a word, as when this Mac slept, may never do.
        private func send<Kind: Message>(_ kind: Kind.Type, _ parameters: Kind.Request) async throws -> Kind.Reply {
            let encoded = try await parameters.encode()
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let reply = peer.enqueuePreencoded(id: Kind.id.rawValue, data: encoded)
            return try await requests.wait {
                let response = try await reply.wait()
                return try await .decode(response)
            }
        }

        /// Whether this runs on `connection`.
        func uses(_ connection: NWConnection) -> Bool {
            self.connection === connection
        }

        func handshake(password: String?) async throws -> (isAuthenticated: Bool, device: MacDevice) {
            let reply = try await _handshake(parameters: .init(version: UTMRemoteMessageServer.version, password: password))
            guard reply.version == UTMRemoteMessageServer.version else {
                throw ClientError.versionMismatch
            }
            capabilities = reply.capabilities
            return (isAuthenticated: reply.isAuthenticated, device: MacDevice(model: reply.model))
        }

        func listVirtualMachines() async throws -> [UUID] {
            try await _listVirtualMachines(parameters: .init()).ids
        }

        func listVirtualMachinesSnapshot() async throws -> (ids: [UUID], sequence: UInt64) {
            let encoded = try M.ListVirtualMachines.Request().encode()
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let reply = peer.enqueuePreencoded(id: M.ListVirtualMachines.id.rawValue, data: encoded)
            return try await requests.wait {
                let sequenced = try await reply.waitWithSequence()
                let decoded = try M.ListVirtualMachines.Reply.decode(sequenced.data)
                return (ids: decoded.ids, sequence: sequenced.rxSequence)
            }
        }

        func reorderVirtualMachines(fromIds ids: [UUID], toOffset offset: Int) async throws {
            try await _reorderVirtualMachines(parameters: .init(ids: ids, offset: offset))
        }

        func getVirtualMachineInformation(for ids: [UUID]) async throws -> [M.VirtualMachineInformation] {
            try await _getVirtualMachineInformation(parameters: .init(ids: ids)).informations
        }

        func getQEMUConfiguration(for id: UUID) async throws -> UTMQemuConfiguration {
            try await _getQEMUConfiguration(parameters: .init(id: id)).configuration
        }

        func getPackageSize(for id: UUID) async throws -> Int64 {
            try await _getPackageSize(parameters: .init(id: id)).size
        }

        func getPackageFile(for id: UUID, relativePathComponents: [String]) async throws -> URL {
            let fm = FileManager.default
            let packageUrl = try packageUrl(for: id)
            let fileUrl = packageUrl.appendingPathComponent(relativePathComponents.joined(separator: "_"))
            var lastModified: Date?
            if fm.fileExists(atPath: fileUrl.path) {
                lastModified = try? fm.attributesOfItem(atPath: fileUrl.path)[.modificationDate] as? Date
            }
            let reply = try await _getPackageFile(parameters: .init(id: id, relativePathComponents: relativePathComponents, lastModified: lastModified))
            if let data = reply.data {
                fm.createFile(atPath: fileUrl.path, contents: data, attributes: [.modificationDate: reply.lastModified])
            }
            return fileUrl
        }

        func sendPackageFile(for id: UUID, relativePathComponents: [String], data: Data) async throws {
            let fm = FileManager.default
            let packageUrl = try packageUrl(for: id)
            let fileUrl = packageUrl.appendingPathComponent(relativePathComponents.joined(separator: "_"))
            guard fm.createFile(atPath: fileUrl.path, contents: data) else {
                throw ConnectionError.failedToAccessFile
            }
            guard let lastModified = try fm.attributesOfItem(atPath: fileUrl.path)[.modificationDate] as? Date else {
                throw ConnectionError.failedToAccessFile
            }
            try await _sendPackageFile(parameters: .init(id: id, relativePathComponents: relativePathComponents, lastModified: lastModified, data: data))
        }

        func deletePackageFile(for id: UUID, relativePathComponents: [String]) async throws {
            let fm = FileManager.default
            let packageUrl = try packageUrl(for: id)
            let fileUrl = packageUrl.appendingPathComponent(relativePathComponents.joined(separator: "_"))
            try fm.removeItem(at: fileUrl)
            try await _deletePackageFile(parameters: .init(id: id, relativePathComponents: relativePathComponents))
        }

        func mountGuestToolsOnVirtualMachine(id: UUID) async throws {
            try await _mountGuestToolsOnVirtualMachine(parameters: .init(id: id))
        }

        func startVirtualMachine(id: UUID, options: UTMVirtualMachineStartOptions) async throws -> UTMRemoteMessageServer.StartVirtualMachine.ServerInformation {
            return try await _startVirtualMachine(parameters: .init(id: id, options: options)).serverInfo
        }

        func stopVirtualMachine(id: UUID, method: UTMVirtualMachineStopMethod) async throws {
            try await _stopVirtualMachine(parameters: .init(id: id, method: method))
        }

        func restartVirtualMachine(id: UUID) async throws {
            try await _restartVirtualMachine(parameters: .init(id: id))
        }

        func pauseVirtualMachine(id: UUID) async throws {
            try await _pauseVirtualMachine(parameters: .init(id: id))
        }

        func resumeVirtualMachine(id: UUID) async throws {
            try await _resumeVirtualMachine(parameters: .init(id: id))
        }

        func saveSnapshotVirtualMachine(id: UUID, name: String?) async throws {
            try await _saveSnapshotVirtualMachine(parameters: .init(id: id, name: name))
        }

        func deleteSnapshotVirtualMachine(id: UUID, name: String?) async throws {
            try await _deleteSnapshotVirtualMachine(parameters: .init(id: id, name: name))
        }

        func restoreSnapshotVirtualMachine(id: UUID, name: String?) async throws {
            try await _restoreSnapshotVirtualMachine(parameters: .init(id: id, name: name))
        }

        func flClash(id: UUID, action: M.FlClashControl.Action) async throws -> M.FlClashControl.Reply {
            guard capabilities?.contains(.hasFlClashControls) == true else { throw ClientError.versionMismatch }
            return try await send(M.FlClashControl.self, .init(id: id, action: action))
        }

        func changePointerTypeVirtualMachine(id: UUID, toTabletMode tablet: Bool) async throws {
            try await _changePointerTypeVirtualMachine(parameters: .init(id: id, isTabletMode: tablet))
        }

        func openDisplay(id: UUID, codecs: [String], maxWidth: Int, maxHeight: Int, frameRate: Int, bitrate: Int? = nil) async throws -> M.OpenDisplay.Reply {
            let waitOpen = try enqueueOpenDisplay(id: id, codecs: codecs, maxWidth: maxWidth, maxHeight: maxHeight, frameRate: frameRate, bitrate: bitrate)
            return try await waitOpen().reply
        }

        func enqueueOpenDisplay(
            id: UUID,
            codecs: [String],
            maxWidth: Int,
            maxHeight: Int,
            frameRate: Int,
            bitrate: Int? = nil,
            onReplySequence: (@Sendable (UInt64) -> Void)? = nil
        ) throws -> @Sendable () async throws -> (reply: M.OpenDisplay.Reply, rxSequence: UInt64) {
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let encoded = try M.OpenDisplay.Request(id: id, codecs: codecs, maxWidth: maxWidth, maxHeight: maxHeight, frameRate: frameRate, bitrate: bitrate).encode()
            let reply = peer.enqueuePreencoded(
                id: M.OpenDisplay.id.rawValue,
                data: encoded,
                onSuccessSequence: onReplySequence
            )
            let requests = requests
            return {
                try await requests.wait {
                    let sequenced = try await reply.waitWithSequence()
                    return (reply: try .decode(sequenced.data), rxSequence: sequenced.rxSequence)
                }
            }
        }

        func closeDisplay(id: UUID) async throws {
            _ = try await send(M.CloseDisplay.self, .init(id: id))
        }

        func enqueueCloseDisplay(id: UUID) throws -> @Sendable () async throws -> Void {
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let encoded = try M.CloseDisplay.Request(id: id).encode()
            let reply = peer.enqueuePreencoded(id: M.CloseDisplay.id.rawValue, data: encoded)
            let requests = requests
            return {
                _ = try await requests.wait {
                    try await reply.wait()
                }
            }
        }

        func sendDisplayPointer(id: UUID, sequence: UInt32, x: Double, y: Double, buttons: Int) async throws {
            _ = try await send(M.SendDisplayPointer.self, .init(id: id, sequence: sequence, x: x, y: y, buttons: buttons))
        }

        func enqueueDisplayPointer(id: UUID, sequence: UInt32, x: Double, y: Double, buttons: Int) throws -> @Sendable () async throws -> Void {
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let encoded = try M.SendDisplayPointer.Request(id: id, sequence: sequence, x: x, y: y, buttons: buttons).encode()
            let reply = peer.enqueuePreencoded(id: M.SendDisplayPointer.id.rawValue, data: encoded)
            let requests = requests
            return {
                _ = try await requests.wait {
                    try await reply.wait()
                }
            }
        }

        func sendDisplayScroll(id: UUID, deltaX: Double, deltaY: Double, isLines: Bool) async throws {
            _ = try await send(M.SendDisplayScroll.self, .init(id: id, deltaX: deltaX, deltaY: deltaY, isLines: isLines))
        }

        func enqueueDisplayScroll(id: UUID, deltaX: Double, deltaY: Double, isLines: Bool) throws -> @Sendable () async throws -> Void {
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let encoded = try M.SendDisplayScroll.Request(id: id, deltaX: deltaX, deltaY: deltaY, isLines: isLines).encode()
            let reply = peer.enqueuePreencoded(id: M.SendDisplayScroll.id.rawValue, data: encoded)
            let requests = requests
            return {
                _ = try await requests.wait {
                    try await reply.wait()
                }
            }
        }

        func sendDisplayKey(id: UUID, scanCode: Int, isDown: Bool) async throws {
            _ = try await send(M.SendDisplayKey.self, .init(id: id, scanCode: scanCode, isDown: isDown))
        }

        /// Presses and releases keys in order, close together; only on a Mac with `hasDisplayKeySequences`.
        func sendDisplayKeys(id: UUID, keys: [(scanCode: Int, isDown: Bool)]) async throws {
            _ = try await send(M.SendDisplayKeys.self, .init(id: id, scanCodes: keys.map(\.scanCode), isDown: keys.map(\.isDown)))
        }

        func sendDisplayText(id: UUID, text: String) async throws {
            _ = try await send(M.SendDisplayText.self, .init(id: id, text: text))
        }

        func configureDisplay(id: UUID, isKeyframeRequested: Bool, source: String? = nil, bitrate: Int? = nil) async throws -> String {
            try await send(M.ConfigureDisplay.self, .init(id: id, isKeyframeRequested: isKeyframeRequested, source: source, bitrate: bitrate)).diagnostics
        }

        func enqueueConfigureDisplay(id: UUID, isKeyframeRequested: Bool, source: String? = nil, bitrate: Int? = nil) throws -> @Sendable () async throws -> String {
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let encoded = try M.ConfigureDisplay.Request(id: id, isKeyframeRequested: isKeyframeRequested, source: source, bitrate: bitrate).encode()
            let reply = peer.enqueuePreencoded(id: M.ConfigureDisplay.id.rawValue, data: encoded)
            let requests = requests
            return {
                try await requests.wait {
                    let replyData = try await reply.wait()
                    return try M.ConfigureDisplay.Reply.decode(replyData).diagnostics
                }
            }
        }

        /// Turns a display's sound on or off; why there is none, if so.
        func configureDisplayAudio(id: UUID, isEnabled: Bool) async throws -> String? {
            try await send(M.ConfigureDisplayAudio.self, .init(id: id, isEnabled: isEnabled)).unavailableReason
        }

        func enqueueConfigureDisplayAudio(id: UUID, isEnabled: Bool) throws -> @Sendable () async throws -> String? {
            guard !requests.isClosed else {
                throw ClientError.connectionClosed
            }
            let encoded = try M.ConfigureDisplayAudio.Request(id: id, isEnabled: isEnabled).encode()
            let reply = peer.enqueuePreencoded(id: M.ConfigureDisplayAudio.id.rawValue, data: encoded)
            let requests = requests
            return {
                try await requests.wait {
                    let replyData = try await reply.wait()
                    return try M.ConfigureDisplayAudio.Reply.decode(replyData).unavailableReason
                }
            }
        }

        /// Pastes in a display's virtual machine through the Mac's clipboard: puts text there when given, and presses
        /// Command-V when `pastes`. Why it does not, if so; the Mac pastes in the background.
        func pasteDisplayClipboard(id: UUID, text: String?, pastes: Bool) async throws -> String? {
            try await send(M.PasteDisplayClipboard.self, .init(id: id, text: text, pastes: pastes)).unavailableReason
        }

        /// Copies the selection in a display's virtual machine; why it does not, if so. The text follows in
        /// `DisplayClipboardDidCopy`.
        func copyDisplayClipboard(id: UUID) async throws -> String? {
            try await send(M.CopyDisplayClipboard.self, .init(id: id)).unavailableReason
        }

        private func packageUrl(for id: UUID) throws -> URL {
            let fm = FileManager.default
            let cacheUrl = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let packageUrl = cacheUrl.appendingPathComponent(id.uuidString)
            if !fm.fileExists(atPath: packageUrl.path) {
                try fm.createDirectory(at: packageUrl, withIntermediateDirectories: false)
            }
            return packageUrl
        }

        private func _handshake(parameters: M.ServerHandshake.Request) async throws -> M.ServerHandshake.Reply {
            try await send(M.ServerHandshake.self, parameters)
        }

        private func _listVirtualMachines(parameters: M.ListVirtualMachines.Request) async throws -> M.ListVirtualMachines.Reply {
            try await send(M.ListVirtualMachines.self, parameters)
        }

        @discardableResult
        private func _reorderVirtualMachines(parameters: M.ReorderVirtualMachines.Request) async throws -> M.ReorderVirtualMachines.Reply {
            try await send(M.ReorderVirtualMachines.self, parameters)
        }

        private func _getVirtualMachineInformation(parameters: M.GetVirtualMachineInformation.Request) async throws -> M.GetVirtualMachineInformation.Reply {
            try await send(M.GetVirtualMachineInformation.self, parameters)
        }

        private func _getQEMUConfiguration(parameters: M.GetQEMUConfiguration.Request) async throws -> M.GetQEMUConfiguration.Reply {
            try await send(M.GetQEMUConfiguration.self, parameters)
        }

        private func _getPackageSize(parameters: M.GetPackageSize.Request) async throws -> M.GetPackageSize.Reply {
            try await send(M.GetPackageSize.self, parameters)
        }

        private func _getPackageFile(parameters: M.GetPackageFile.Request) async throws -> M.GetPackageFile.Reply {
            try await send(M.GetPackageFile.self, parameters)
        }

        @discardableResult
        private func _sendPackageFile(parameters: M.SendPackageFile.Request) async throws -> M.SendPackageFile.Reply {
            try await send(M.SendPackageFile.self, parameters)
        }

        @discardableResult
        private func _deletePackageFile(parameters: M.DeletePackageFile.Request) async throws -> M.DeletePackageFile.Reply {
            try await send(M.DeletePackageFile.self, parameters)
        }

        @discardableResult
        private func _mountGuestToolsOnVirtualMachine(parameters: M.MountGuestToolsOnVirtualMachine.Request) async throws -> M.MountGuestToolsOnVirtualMachine.Reply {
            try await send(M.MountGuestToolsOnVirtualMachine.self, parameters)
        }

        private func _startVirtualMachine(parameters: M.StartVirtualMachine.Request) async throws -> M.StartVirtualMachine.Reply {
            try await send(M.StartVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _stopVirtualMachine(parameters: M.StopVirtualMachine.Request) async throws -> M.StopVirtualMachine.Reply {
            try await send(M.StopVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _restartVirtualMachine(parameters: M.RestartVirtualMachine.Request) async throws -> M.RestartVirtualMachine.Reply {
            try await send(M.RestartVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _pauseVirtualMachine(parameters: M.PauseVirtualMachine.Request) async throws -> M.PauseVirtualMachine.Reply {
            try await send(M.PauseVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _resumeVirtualMachine(parameters: M.ResumeVirtualMachine.Request) async throws -> M.ResumeVirtualMachine.Reply {
            try await send(M.ResumeVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _saveSnapshotVirtualMachine(parameters: M.SaveSnapshotVirtualMachine.Request) async throws -> M.SaveSnapshotVirtualMachine.Reply {
            try await send(M.SaveSnapshotVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _deleteSnapshotVirtualMachine(parameters: M.DeleteSnapshotVirtualMachine.Request) async throws -> M.DeleteSnapshotVirtualMachine.Reply {
            try await send(M.DeleteSnapshotVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _restoreSnapshotVirtualMachine(parameters: M.RestoreSnapshotVirtualMachine.Request) async throws -> M.RestoreSnapshotVirtualMachine.Reply {
            try await send(M.RestoreSnapshotVirtualMachine.self, parameters)
        }

        @discardableResult
        private func _changePointerTypeVirtualMachine(parameters: M.ChangePointerTypeVirtualMachine.Request) async throws -> M.ChangePointerTypeVirtualMachine.Reply {
            try await send(M.ChangePointerTypeVirtualMachine.self, parameters)
        }
    }
}

extension UTMRemoteClient {
    enum ConnectionError: LocalizedError {
        case cannotDetermineHost
        case cannotFindFingerprint
        case passwordRequired
        case passwordInvalid
        case fingerprintUntrusted(State.ServerFingerprint)
        case fingerprintMismatch(State.ServerFingerprint)
        case failedToAccessFile

        var errorDescription: String? {
            switch self {
            case .cannotDetermineHost:
                return NSLocalizedString("Failed to determine host name.", comment: "UTMRemoteClient")
            case .cannotFindFingerprint:
                return NSLocalizedString("Failed to get host fingerprint.", comment: "UTMRemoteClient")
            case .passwordRequired:
                return NSLocalizedString("Password is required.", comment: "UTMRemoteClient")
            case .passwordInvalid:
                return NSLocalizedString("Password is incorrect.", comment: "UTMRemoteClient")
            case .fingerprintUntrusted(_):
                return NSLocalizedString("This host is not yet trusted. You should verify that the fingerprints match what is displayed on the host and then select Trust to continue.", comment: "UTMRemoteClient")
            case .fingerprintMismatch(_):
                return String.localizedStringWithFormat(NSLocalizedString("The host fingerprint does not match the saved value. This means that UTM Server was reset, a different host is using the same name, or an attacker is pretending to be the host. For your protection, you need to delete this saved host to continue.", comment: "UTMRemoteClient"))
            case .failedToAccessFile:
                return NSLocalizedString("Failed to access file.", comment: "UTMRemoteClient")
            }
        }
    }

    enum ClientError: LocalizedError {
        case versionMismatch
        case connectionClosed
        case displayNotOpen

        var errorDescription: String? {
            switch self {
            case .versionMismatch:
                return NSLocalizedString("The server interface version does not match the client.", comment: "UTMRemoteClient")
            case .connectionClosed:
                return NSLocalizedString("The connection to the Mac was closed.", comment: "UTMRemoteClient")
            case .displayNotOpen:
                return NSLocalizedString("The display is not open.", comment: "UTMRemoteClient")
            }
        }
    }

    /// The Mac did not answer in time.
    struct NoAnswer: Error {}

    /// The result of `request`, or `NoAnswer` when `seconds` pass first, or `CancellationError` when the calling task
    /// is cancelled first. A request waits for its reply for as long as its connection stays open: it is left to
    /// finish alone.
    static func withDeadline<T>(_ seconds: Double, _ request: @escaping () async throws -> T) async throws -> T {
        let result = FirstResult<T>()
        let work = Task {
            do {
                result.resume(with: .success(try await request()))
            } catch {
                result.resume(with: .failure(error))
            }
        }
        let deadline = Task {
            try await Task.sleep(nanoseconds: UInt64(seconds * Double(NSEC_PER_SEC)))
            result.resume(with: .failure(NoAnswer()))
        }
        defer {
            deadline.cancel()
            work.cancel()
        }
        return try await result.value
    }
}

/// The requests on a connection that wait for their replies, which end when the connection is closed here.
private final class PendingRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var nextID = 0
    private var waiting: [Int: (Error) -> Void] = [:]

    var isClosed: Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        return closed
    }

    /// The reply to `request`, unless the connection is closed or the calling task is cancelled first.
    func wait<T>(for request: @escaping () async throws -> T) async throws -> T {
        let result = FirstResult<T>()
        guard let id = add({ result.resume(with: .failure($0)) }) else {
            throw UTMRemoteClient.ClientError.connectionClosed
        }
        defer {
            remove(id)
        }
        let task = Task {
            do {
                result.resume(with: .success(try await request()))
            } catch {
                result.resume(with: .failure(error))
            }
        }
        defer {
            task.cancel()
        }
        return try await result.value
    }

    /// Ends the requests still waiting, and fails those made after.
    func close() {
        lock.lock()
        closed = true
        let waiting = Array(self.waiting.values)
        self.waiting.removeAll()
        lock.unlock()
        for fail in waiting {
            fail(UTMRemoteClient.ClientError.connectionClosed)
        }
    }

    private func add(_ fail: @escaping (Error) -> Void) -> Int? {
        lock.lock()
        defer {
            lock.unlock()
        }
        guard !closed else {
            return nil
        }
        let id = nextID
        nextID += 1
        waiting[id] = fail
        return id
    }

    private func remove(_ id: Int) {
        lock.lock()
        waiting.removeValue(forKey: id)
        lock.unlock()
    }
}

/// The first of results that race, such as a reply and a deadline; the rest are ignored.
private final class FirstResult<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var continuation: CheckedContinuation<T, Error>?

    /// The first result, or `CancellationError` when the calling task is cancelled first. One task waits for it.
    var value: T {
        get async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    wait(with: continuation)
                }
            } onCancel: {
                resume(with: .failure(CancellationError()))
            }
        }
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    private func wait(with continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result = result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }
}

extension Connection.ConnectionError: @retroactive LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .localNetworkDenied:
            return NSLocalizedString("Please allow this app to access your local network when prompted or in Settings.", comment: "UTMRemoteClient")
        }
    }
}
