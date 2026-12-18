//
// Copyright © 2023 osy. All rights reserved.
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
import Combine
import IOKit.ps
import IOKit.pwr_mgt
import Network
import notify
import SwiftConnect
import SwiftPortmap
import UserNotifications

let service = "_utm_server._tcp"

actor UTMRemoteServer {
    fileprivate let data: UTMData
    private let keyManager = UTMRemoteKeyManager(forClient: false)
    private let center = UNUserNotificationCenter.current()
    private let connectionQueue = DispatchQueue(label: "UTM Remote Server Connection")
    let state: State

    private var cancellables = Set<AnyCancellable>()
    private var notificationDelegate: NotificationDelegate?
    private var listener: Task<Void, Error>?
    private var pendingConnections: [State.ClientFingerprint: Connection] = [:]
    private var establishedConnections: [State.ClientFingerprint: Remote] = [:]
    private var natPort: SwiftPortmap.Port?
    /// The `UTMRemoteRelayHost` while relay mode is on; untyped because it needs macOS 12.3.
    private var relayHost: AnyObject?
    private var serverGeneration: UInt64 = 0
    private var isStartingServer = false

    private func _replaceCancellables(with set: Set<AnyCancellable>) {
        cancellables = set
    }

    @Setting("ServerAutostart") private var isServerAutostart: Bool = false
    @Setting("ServerExternal") private var isServerExternal: Bool = false
    @Setting("ServerAutoblock") private var isServerAutoblock: Bool = false
    @Setting("ServerPort") private var serverPort: Int = 0
    @Setting("ServerPasswordRequired") private var isServerPasswordRequired: Bool = false
    @Setting("ServerPassword") private var serverPassword: String = ""
    @Setting("ServerRelayEnabled") private var isServerRelayEnabled: Bool = false
    @Setting("ServerRelayAddress") private var serverRelayAddress: String = ""
    @Setting("ServerRelayToken") private var serverRelayToken: String = ""
    @Setting("ServerLocalNetwork") private var isServerLocalNetworkEnabled: Bool = true

    @MainActor
    init(data: UTMData) {
        let _state = State()
        var _cancellables = Set<AnyCancellable>()
        self.data = data
        self.state = _state

        _cancellables.insert(_state.$approvedClients.sink { approved in
            Task {
                await self.approvedClientsHasChanged(approved)
            }
        })
        _cancellables.insert(_state.$blockedClients.sink { blocked in
            Task {
                await self.blockedClientsHasChanged(blocked)
            }
        })
        _cancellables.insert(_state.$connectedClients.sink { _ in
            Task {
                await self.connectedClientsHasChanged()
            }
        })
        _cancellables.insert(_state.$serverAction.sink { action in
            guard action != .none else {
                return
            }
            Task {
                switch action {
                case .stop:
                    await self.stop()
                    break
                case .start:
                    await self.start()
                    break
                case .reset:
                    await self.resetServer()
                    break
                default:
                    break
                }
                self.state.requestServerAction(.none)
            }
        })
        // this is a really ugly way to make sure that we keep a reference to the AnyCancellables even though
        // we cannot access self._cancellables from init() due to it being associated with @MainActor.
        // it should be fine because we only need to make sure the references are not dropped, we will never
        // actually read from _cancellables
        Task {
            await self._replaceCancellables(with: _cancellables)
        }
    }

    private func withErrorNotification(_ body: () async throws -> Void) async {
        do {
            try await body()
        } catch {
            if case .silentError(let error) = error as? ServerError {
                logger.error("Error message inhibited: \(error)")
            } else {
                await notifyError(error)
            }
        }
    }

    private var metadata: NWTXTRecord {
        NWTXTRecord(["Model": MacDevice.current.model])
    }

    func start() async {
        guard !isStartingServer else {
            return
        }
        isStartingServer = true
        defer {
            isStartingServer = false
        }
        do {
            try await center.requestAuthorization(options: .alert)
        } catch {
            logger.error("Failed to authorize notifications.")
        }
        await withErrorNotification {
            guard await !state.isServerActive else {
                return
            }
            serverGeneration &+= 1
            let generation = serverGeneration
            try await keyManager.load()
            guard generation == serverGeneration else {
                return
            }
            await state.setServerFingerprint(keyManager.fingerprint!)
            registerNotifications()
            await startRelay(generation: generation)
            guard generation == serverGeneration else {
                stopRelay()
                unregisterNotifications()
                return
            }
            guard isServerLocalNetworkEnabled || !isServerRelayEnabled else {
                // only through the relay: nothing listens on the local network, nor is announced there
                await state.setServerActive(true)
                return
            }
            listener = Task {
                await withErrorNotification {
                    if isServerExternal && serverPort > 0 && serverPort <= UInt16.max {
                        natPort = Port.TCP(internalPort: UInt16(serverPort))
                        natPort!.mappingChangedHandler = { port in
                            Task {
                                let address = try? await port.externalIpv4Address
                                let port = try? await port.externalPort
                                await self.state.setExternalAddress(address, port: port)
                            }
                        }
                        await withErrorNotification {
                            guard try await natPort!.externalPort == serverPort else {
                                throw ServerError.natReservationMismatch(serverPort)
                            }
                        }
                    }
                    try await listen(generation: generation)
                }
                natPort = nil
                // stop() cancels this task and waits for it, which this task cannot do for itself:
                // when the listener ended on its own, let go of it first
                if !Task.isCancelled, generation == serverGeneration {
                    listener = nil
                    await stop()
                }
            }
            await state.setServerActive(true)
        }
    }

    /// Takes clients on the local network until the server stops. Bonjour can fail the listener, as it
    /// does when the system's mDNSResponder restarts: listen again then, after a pause that grows while
    /// it keeps failing, instead of stopping the server and its relay with it.
    private func listen(generation: UInt64) async throws {
        let port = serverPort > 0 && serverPort <= UInt16.max ? NWEndpoint.Port(integerLiteral: UInt16(serverPort)) : .any
        var failures = 0
        while !Task.isCancelled && generation == serverGeneration {
            let started = Date()
            do {
                for try await rawConnection in Connection.advertise(on: port, forServiceType: service, txtRecord: metadata, connectionQueue: connectionQueue, identity: keyManager.identity) {
                    Task {
                        await self.acceptLocalConnection(rawConnection, generation: generation)
                    }
                }
                // the listener was cancelled: the server is stopping
                return
            } catch Connection.ConnectionError.localNetworkDenied {
                // only the user can allow it
                throw Connection.ConnectionError.localNetworkDenied
            } catch {
                // a listener that ran for a while failed afresh: the pauses start over
                failures = Date().timeIntervalSince(started) > 30 ? 1 : failures + 1
                if failures == 3 {
                    await notifyError(error)
                }
                let delay = min(30, 1 << min(failures - 1, 5))
                logger.debug("server listener failed: \(error); listening again in \(delay) s")
                try? await Task.sleep(nanoseconds: UInt64(delay) * NSEC_PER_SEC)
            }
        }
    }

    /// Completes the TLS handshake of an accepted local connection off the listener loop, cancelling it if it
    /// stalls so one half-open socket cannot block other clients from connecting.
    private func acceptLocalConnection(_ rawConnection: NWConnection, generation: UInt64) async {
        guard generation == serverGeneration else {
            rawConnection.cancel()
            return
        }
        let connectionQueue = connectionQueue
        let connection = try? await UTMRemoteClient.withDeadline(15) {
            try await Connection(connection: rawConnection, connectionQueue: connectionQueue) { connection, error in
                Task {
                    guard let fingerprint = connection.fingerprint else {
                        return
                    }
                    if !(error is NWError) {
                        // connection errors are too noisy
                        await self.notifyError(error)
                    }
                    await self.disconnect(fingerprint, ifEstablishedWith: connection.connection)
                }
            }
        }
        if let connection = connection {
            await newRemoteConnection(connection, generation: generation)
        }
    }

    func stop() async {
        serverGeneration &+= 1
        await MainActor.run {
            state.setServerActive(false)
            state.disconnectAll()
            state.setExternalAddress()
        }
        for connection in pendingConnections.values {
            connection.close()
        }
        pendingConnections.removeAll()
        let activeRemotes = Array(establishedConnections.values)
        establishedConnections.removeAll()
        for remote in activeRemotes {
            remote.close()
            Task { @MainActor in
                await suspendSessions(for: remote)
            }
        }
        stopRelay()
        unregisterNotifications()
        if let listener = listener {
            self.listener = nil
            listener.cancel()
            _ = await listener.result
        }
    }

    private func newRemoteConnection(_ connection: Connection, generation: UInt64) async {
        guard generation == serverGeneration, await state.isServerActive, generation == serverGeneration else {
            connection.close()
            return
        }
        var remoteAddress = connection.connection.endpoint.hostname ?? "\(connection.connection.endpoint)"
        if UTMRemoteRelaySession.session(of: connection.connection) != nil {
            remoteAddress = String.localizedStringWithFormat(NSLocalizedString("%@ (relay)", comment: "UTMRemoteServer"), remoteAddress)
        }
        guard let fingerprint = connection.fingerprint else {
            connection.close()
            return
        }
        guard await !state.isBlocked(fingerprint), generation == serverGeneration, await state.isServerActive else {
            connection.close()
            return
        }
        await state.seen(fingerprint, name: remoteAddress)
        let isApproved = await state.isApproved(fingerprint)
        guard generation == serverGeneration, await state.isServerActive else {
            connection.close()
            return
        }
        if isApproved {
            await notifyNewConnection(remoteAddress: remoteAddress, fingerprint: fingerprint)
            await establishConnection(connection, generation: generation)
        } else if isServerAutoblock {
            await state.block(fingerprint)
            connection.close()
        } else {
            pendingConnections[fingerprint]?.close()
            pendingConnections[fingerprint] = connection
            await notifyNewConnection(remoteAddress: remoteAddress, fingerprint: fingerprint, isUnknown: true)
        }
    }

    /// Registers with the relay server when relay mode is on. A relay problem is reported but does
    /// not stop the server, which still serves the local network.
    private func startRelay(generation: UInt64) async {
        guard isServerRelayEnabled else {
            return
        }
        guard #available(macOS 12.3, *) else {
            await notifyError(UTMRemoteRelayError.unsupportedSystem)
            return
        }
        guard let address = UTMRemoteRelayAddress(serverRelayAddress) else {
            await notifyError(UTMRemoteRelayError.invalidAddress(serverRelayAddress))
            return
        }
        do {
            let host = UTMRemoteRelayHost(address: address, token: serverRelayToken, identity: try UTMRemoteRelayIdentity(keyManager.identity))
            host.statusHandler = { [weak self, weak host] status in
                Task {
                    await self?.relayStatusDidChange(status, from: host)
                }
            }
            host.sessionHandler = { [weak self] connection, _ in
                Task {
                    await self?.newRelayedConnection(connection, generation: generation)
                }
            }
            relayHost = host
            host.start()
        } catch {
            await notifyError(error)
        }
    }

    private func stopRelay() {
        if #available(macOS 12.3, *), let host = relayHost as? UTMRemoteRelayHost {
            host.stop()
        }
        relayHost = nil
        let serverState = self.state
        Task { @MainActor in
            serverState.setRelayStatus(nil)
        }
    }

    @available(macOS 12.3, *)
    private func relayStatusDidChange(_ status: UTMRemoteRelayHost.Status, from host: UTMRemoteRelayHost?) async {
        guard let host = host, host === relayHost else {
            return
        }
        let relayStatus: State.RelayStatus?
        switch status {
        case .stopped:
            relayStatus = nil
        case .connecting:
            relayStatus = .connecting
        case .connected:
            relayStatus = .connected
        case .disconnected(let reason):
            logger.debug("relay connection lost: \(reason)")
            relayStatus = .disconnected(reason)
        }
        await state.setRelayStatus(relayStatus)
    }

    /// A client the relay paired with us: once its handshake proves who it is, it is approved or
    /// blocked like a client on the local network.
    private func newRelayedConnection(_ connection: NWConnection, generation: UInt64) async {
        guard generation == serverGeneration else {
            connection.cancel()
            return
        }
        // the session handshake times out on its own, but only once TCP is up; don't wait forever for that
        let connectionQueue = connectionQueue
        let timeout = Double(UTMRemoteRelay.handshakeTimeout * 2)
        do {
            let relayed = try await UTMRemoteClient.withDeadline(timeout) {
                try await Connection(connection: connection, connectionQueue: connectionQueue) { connection, error in
                    Task {
                        guard let fingerprint = connection.fingerprint else {
                            return
                        }
                        if !(error is NWError) {
                            await self.notifyError(error)
                        }
                        await self.disconnect(fingerprint, ifEstablishedWith: connection.connection)
                    }
                }
            }
            await newRemoteConnection(relayed, generation: generation)
        } catch {
            let failure = UTMRemoteRelaySession.session(of: connection)?.failure
            logger.debug("relayed session failed: \(failure?.localizedDescription ?? error.localizedDescription)")
        }
    }

    private func approvedClientsHasChanged(_ approvedClients: Set<State.Client>) async {
        let generation = serverGeneration
        for approvedClient in approvedClients {
            if let connection = pendingConnections.removeValue(forKey: approvedClient.fingerprint) {
                await establishConnection(connection, generation: generation)
            }
        }
    }

    private func blockedClientsHasChanged(_ blockedClients: Set<State.Client>) {
        for blockedClient in blockedClients {
            if let connection = pendingConnections.removeValue(forKey: blockedClient.fingerprint) {
                connection.close()
            }
            if let remote = establishedConnections.removeValue(forKey: blockedClient.fingerprint) {
                remote.close()
                Task { @MainActor in
                    await suspendSessions(for: remote)
                }
            }
        }
    }

    private func connectedClientsHasChanged() async {
        let (connectedClients, snapshotGeneration) = await MainActor.run {
            (state.connectedClients, state.connectionGeneration)
        }
        for (client, candidate) in establishedConnections {
            if !connectedClients.contains(client), candidate.establishedGeneration <= snapshotGeneration {
                if let remote = establishedConnections.removeValue(forKey: client) {
                    remote.close()
                    Task { @MainActor in
                        await suspendSessions(for: remote)
                    }
                }
            }
        }
    }

    @MainActor
    private func migrateSessions(from previous: Remote, to current: Remote) {
        for window in data.vmWindows.values {
            if let session = window as? VMRemoteSessionState, session.client?.id == previous.id {
                session.client = current
            }
        }
    }

    @MainActor
    private func suspendSessions(for remote: Remote) async {
        let sessions = data.vmWindows.compactMap {
            if let session = $0.value as? VMRemoteSessionState {
                return ($0.key, session)
            } else {
                return nil
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for (vm, session) in sessions {
                if session.client?.id == remote.id {
                    session.client = nil
                    group.addTask {
                        try? await vm.wrapped?.pause()
                    }
                }
            }
            await group.waitForAll()
        }
    }

    private func establishConnection(_ connection: Connection, generation: UInt64) async {
        guard generation == serverGeneration, let fingerprint = connection.fingerprint else {
            connection.close()
            return
        }
        await withErrorNotification {
            let remote = Remote(connection: connection.connection)
            let local = Local(server: self, client: remote)
            let peer = UTMRemotePeer(connection: connection, localInterface: local)
            remote.peer = peer
            do {
                try await UTMRemoteClient.withDeadline(15) {
                    try await remote.handshake()
                }
            } catch {
                local.rejectActivation()
                await remote.closeAndWait()
                if let error = error as? NWError, case .posix(let code) = error, code == .ECONNRESET {
                    // if the user canceled the connection, we don't do anything
                    throw ServerError.silentError(error)
                }
                throw error
            }
            guard generation == serverGeneration, await state.isServerActive, await !state.isBlocked(fingerprint) else {
                local.rejectActivation()
                await remote.closeAndWait()
                return
            }
            let previous = establishedConnections[fingerprint]
            if let previous = previous {
                await migrateSessions(from: previous, to: remote)
                await previous.closeAndWait()
            }
            guard generation == serverGeneration, let connectionGeneration = await state.connectIfPermitted(fingerprint) else {
                local.rejectActivation()
                await remote.closeAndWait()
                return
            }
            remote.establishedGeneration = connectionGeneration
            let displaced = establishedConnections.updateValue(remote, forKey: fingerprint)
            if let displaced = displaced, displaced !== previous {
                await migrateSessions(from: displaced, to: remote)
                await displaced.closeAndWait()
            }
            let stillPermitted = await MainActor.run {
                state.isServerActive && !state.isBlocked(fingerprint) && state.isConnected(fingerprint)
            }
            guard generation == serverGeneration, stillPermitted, establishedConnections[fingerprint] === remote else {
                if establishedConnections[fingerprint] === remote {
                    establishedConnections.removeValue(forKey: fingerprint)
                }
                local.rejectActivation()
                await remote.closeAndWait()
                return
            }
            local.activate()
        }
    }

    /// Disconnect a client after `connection` failed, unless the client has connected again since.
    ///
    /// A closed connection is only noticed when a later write to it fails, which can be well after the
    /// client replaced it.
    private func disconnect(_ fingerprint: State.ClientFingerprint, ifEstablishedWith connection: NWConnection) async {
        guard establishedConnections[fingerprint]?.connection === connection else {
            return
        }
        await state.disconnect(fingerprint)
    }

    private func resetServer() async {
        await withErrorNotification {
            try await keyManager.reset()
            await state.setServerFingerprint(keyManager.fingerprint!)
            // the relay knows this server by its fingerprint, so register again under the new one
            if relayHost != nil {
                stopRelay()
                if await state.isServerActive {
                    await startRelay(generation: serverGeneration)
                }
            }
        }
    }
    
    /// Send message to every connected remote client.
    ///
    /// If any are disconnected, we will gracefully handle the disconnect.
    /// If `body` throws an error for any remote client (excluding NWError), then we ignore it.
    /// - Parameter body: What to broadcast
    func broadcast(_ body: @escaping (Remote) async throws -> Void) async {
        enum BroadcastError: Error {
            case connectionError(NWError, State.ClientFingerprint, NWConnection)
        }
        await withThrowingTaskGroup(of: Void.self) { group in
            for (fingerprint, remote) in establishedConnections {
                if Task.isCancelled {
                    break
                }
                group.addTask {
                    do {
                        try await body(remote)
                    } catch {
                        if let error = error as? NWError {
                            throw BroadcastError.connectionError(error, fingerprint, remote.connection)
                        } else {
                            throw error
                        }
                    }
                }
            }
            while !group.isEmpty {
                switch await group.nextResult() {
                case .failure(let error):
                    if case BroadcastError.connectionError(_, let fingerprint, let connection) = error {
                        // disconnect any clients who failed to respond
                        await disconnect(fingerprint, ifEstablishedWith: connection)
                    } else {
                        logger.error("client returned error on broadcast: \(error)")
                    }
                default:
                    break
                }
            }
        }
    }
}

extension UTMRemoteServer {
    private class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
        private let state: UTMRemoteServer.State

        init(state: UTMRemoteServer.State) {
            self.state = state
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
            .banner
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
            Task {
                let userInfo = response.notification.request.content.userInfo
                guard let hexString = userInfo["FINGERPRINT"] as? String, let fingerprint = State.ClientFingerprint(hexString: hexString) else {
                    return
                }
                switch response.actionIdentifier {
                case "ALLOW_ACTION":
                    await state.approve(fingerprint)
                case "DENY_ACTION":
                    await state.block(fingerprint)
                case "DISCONNECT_ACTION":
                    await state.disconnect(fingerprint)
                default:
                    break
                }
                completionHandler()
            }
        }
    }

    private func registerNotifications() {
        let allowAction = UNNotificationAction(identifier: "ALLOW_ACTION",
                                               title: NSString.localizedUserNotificationString(forKey: "Allow", arguments: nil),
                                               options: [])
        let denyAction = UNNotificationAction(identifier: "DENY_ACTION",
                                              title: NSString.localizedUserNotificationString(forKey: "Deny", arguments: nil),
                                              options: [])
        let disconnectAction = UNNotificationAction(identifier: "DISCONNECT_ACTION",
                                                    title: NSString.localizedUserNotificationString(forKey: "Disconnect", arguments: nil),
                                                    options: [])
        let unknownRemoteCategory = UNNotificationCategory(identifier: "UNKNOWN_REMOTE_CLIENT",
                                                           actions: [denyAction, allowAction],
                                                           intentIdentifiers: [],
                                                           hiddenPreviewsBodyPlaceholder: NSString.localizedUserNotificationString(forKey: "New unknown remote client connection.", arguments: nil),
                                                           options: .customDismissAction)
        let trustedRemoteCategory = UNNotificationCategory(identifier: "TRUSTED_REMOTE_CLIENT",
                                                           actions: [disconnectAction],
                                                           intentIdentifiers: [],
                                                           hiddenPreviewsBodyPlaceholder: NSString.localizedUserNotificationString(forKey: "New trusted remote client connection.", arguments: nil),
                                                           options: [])
        center.setNotificationCategories([unknownRemoteCategory, trustedRemoteCategory])
        notificationDelegate = NotificationDelegate(state: state)
        center.delegate = notificationDelegate
    }

    private func unregisterNotifications() {
        center.setNotificationCategories([])
        notificationDelegate = nil
        center.delegate = nil
    }

    private func notifyNewConnection(remoteAddress: String, fingerprint: State.ClientFingerprint, isUnknown: Bool = false) async {
        let settings = await center.notificationSettings()
        let combinedFingerprint = (fingerprint ^ keyManager.fingerprint!).hexString()
        guard settings.authorizationStatus == .authorized else {
            logger.info("Notifications disabled, ignoring connection request from '\(remoteAddress)' with fingerprint '\(combinedFingerprint)'")
            return
        }
        let content = UNMutableNotificationContent()
        if isUnknown {
            content.title = NSString.localizedUserNotificationString(forKey: "Unknown Remote Client", arguments: nil)
            content.body = NSString.localizedUserNotificationString(forKey: "A client with fingerprint '%@' is attempting to connect.", arguments: [combinedFingerprint])
            content.categoryIdentifier = "UNKNOWN_REMOTE_CLIENT"
        } else {
            content.title = NSString.localizedUserNotificationString(forKey: "Remote Client Connected", arguments: nil)
            content.body = NSString.localizedUserNotificationString(forKey: "Established connection from %@.", arguments: [remoteAddress])
            content.categoryIdentifier = "TRUSTED_REMOTE_CLIENT"
        }
        let clientFingerprint = fingerprint.hexString()
        content.userInfo = ["FINGERPRINT": clientFingerprint]
        let request = UNNotificationRequest(identifier: clientFingerprint,
                                            content: content,
                                            trigger: nil)
        do {
            try await center.add(request)
            if !isUnknown {
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(15)) {
                    self.center.removeDeliveredNotifications(withIdentifiers: [clientFingerprint])
                }
            }
        } catch {
            logger.error("Error sending remote connection request: \(error.localizedDescription)")
        }
    }

    fileprivate func notifyError(_ error: Error) async {
        logger.error("UTM Remote Server error: '\(error)'")
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = NSString.localizedUserNotificationString(forKey: "UTM Remote Server Error", arguments: nil)
        content.body = error.localizedDescription
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        do {
            try await center.add(request)
        } catch {
            logger.error("Error sending error notification: \(error.localizedDescription)")
        }
    }
}

extension UTMRemoteServer {
    @MainActor
    class State: ObservableObject {
        typealias ClientFingerprint = [UInt8]
        typealias ServerFingerprint = [UInt8]
        struct Client: Codable, Identifiable, Hashable {
            let fingerprint: ClientFingerprint
            var name: String
            var lastSeen: Date

            var id: ClientFingerprint {
                fingerprint
            }

            func hash(into hasher: inout Hasher) {
                hasher.combine(fingerprint)
            }

            static func == (lhs: Client, rhs: Client) -> Bool {
                lhs.hashValue == rhs.hashValue
            }
        }

        enum ServerAction {
            case none
            case stop
            case start
            case reset
        }

        @Published var allClients: [Client] {
            didSet {
                let all = Set(allClients)
                approvedClients.subtract(approvedClients.subtracting(all))
                blockedClients.subtract(blockedClients.subtracting(all))
                connectedClients.subtract(connectedClients.subtracting(all.map({ $0.fingerprint })))
            }
        }

        @Published var approvedClients: Set<Client> {
            didSet {
                UserDefaults.standard.setValue(try! approvedClients.propertyList(), forKey: "TrustedClients")
            }
        }

        @Published var blockedClients: Set<Client> {
            didSet {
                UserDefaults.standard.setValue(try! blockedClients.propertyList(), forKey: "BlockedClients")
            }
        }

        @Published var connectedClients = Set<ClientFingerprint>()

        @Published var serverAction: ServerAction = .none

        var isBusy: Bool {
            serverAction != .none
        }

        @Published private(set) var isServerActive = false

        @Published private(set) var serverFingerprint: ServerFingerprint = [] {
            didSet {
                UserDefaults.standard.setValue(serverFingerprint.hexString(), forKey: "ServerFingerprint")
            }
        }

        @Published private(set) var externalIPAddress: String?

        @Published private(set) var externalPort: UInt16?

        enum RelayStatus: Equatable {
            case connecting
            case connected
            case disconnected(String)
        }

        /// Whether UTM is registered with the relay server; nil when relay mode is off.
        @Published private(set) var relayStatus: RelayStatus?

        private let awakeAssertion = AwakeAssertion()

        init() {
            var _approvedClients = Set<Client>()
            if let array = UserDefaults.standard.array(forKey: "TrustedClients") {
                if let clients = try? Set<Client>(fromPropertyList: array) {
                    _approvedClients = clients
                }
            }
            self.approvedClients = _approvedClients
            var _blockedClients = Set<Client>()
            if let array = UserDefaults.standard.array(forKey: "BlockedClients") {
                if let clients = try? Set<Client>(fromPropertyList: array) {
                    _blockedClients = clients
                }
            }
            self.blockedClients = _blockedClients
            self.allClients = Array(_approvedClients) + Array(_blockedClients)
            if let value = UserDefaults.standard.string(forKey: "ServerFingerprint"), let serverFingerprint = ServerFingerprint(hexString: value) {
                self.serverFingerprint = serverFingerprint
            }
        }

        func isConnected(_ fingerprint: ClientFingerprint) -> Bool {
            connectedClients.contains(fingerprint)
        }

        func isApproved(_ fingerprint: ClientFingerprint) -> Bool {
            approvedClients.contains(where: { $0.fingerprint == fingerprint }) && !isBlocked(fingerprint)
        }

        func isBlocked(_ fingerprint: ClientFingerprint) -> Bool {
            blockedClients.contains(where: { $0.fingerprint == fingerprint })
        }

        fileprivate func setServerActive(_ isActive: Bool) {
            isServerActive = isActive
            awakeAssertion.isServerActive = isActive
        }

        func requestServerAction(_ action: ServerAction) {
            serverAction = action
        }

        private func client(forFingerprint fingerprint: ClientFingerprint, name: String? = nil) -> (Int?, Client) {
            if let idx = allClients.firstIndex(where: { $0.fingerprint == fingerprint }) {
                if let name = name {
                    allClients[idx].name = name
                }
                return (idx, allClients[idx])
            } else {
                return (nil, Client(fingerprint: fingerprint, name: name ?? "", lastSeen: Date()))
            }
        }

        func seen(_ fingerprint: ClientFingerprint, name: String? = nil) {
            var (idx, client) = client(forFingerprint: fingerprint, name: name)
            client.lastSeen = Date()
            if let idx = idx {
                allClients[idx] = client
            } else {
                allClients.append(client)
            }
        }

        fileprivate private(set) var connectionGeneration: UInt64 = 0

        fileprivate func connect(_ fingerprint: ClientFingerprint, name: String? = nil) {
            connectionGeneration &+= 1
            connectedClients.insert(fingerprint)
        }

        fileprivate func connectIfPermitted(_ fingerprint: ClientFingerprint) -> UInt64? {
            guard isServerActive && !isBlocked(fingerprint) else {
                return nil
            }
            connectionGeneration &+= 1
            connectedClients.insert(fingerprint)
            return connectionGeneration
        }

        func disconnect(_ fingerprint: ClientFingerprint) {
            connectionGeneration &+= 1
            connectedClients.remove(fingerprint)
        }

        func disconnectAll() {
            connectionGeneration &+= 1
            connectedClients.removeAll()
        }

        func approve(_ fingerprint: ClientFingerprint) {
            let (_, client) = client(forFingerprint: fingerprint)
            approvedClients.insert(client)
            blockedClients.remove(client)
        }

        func block(_ fingerprint: ClientFingerprint) {
            let (_, client) = client(forFingerprint: fingerprint)
            connectionGeneration &+= 1
            approvedClients.remove(client)
            connectedClients.remove(fingerprint)
            blockedClients.insert(client)
        }

        fileprivate func setServerFingerprint(_ fingerprint: ServerFingerprint) {
            serverFingerprint = fingerprint
        }

        fileprivate func setExternalAddress(_ address: String? = nil, port: UInt16? = nil) {
            externalIPAddress = address
            externalPort = port
        }

        fileprivate func setRelayStatus(_ status: RelayStatus?) {
            relayStatus = status
        }
    }
}

extension UTMRemoteServer {
    /// Keeps this Mac from going to sleep on its own while the server is active and the Mac is on a
    /// power adapter, if the user asks for it, so that clients can still reach it. On a battery or a
    /// UPS, the Mac sleeps as usual.
    @MainActor
    final class AwakeAssertion {
        @Setting("ServerPreventSleep") private var isServerPreventSleep: Bool = false

        var isServerActive = false {
            didSet {
                update()
            }
        }

        private var assertion: IOPMAssertionID?
        private var settingsObserver: (any NSObjectProtocol)?
        private var powerSourceToken: Int32 = NOTIFY_TOKEN_INVALID

        init() {
            // settings can change on any thread, which must not wait for the main thread
            settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update()
                }
            }
            // posted when the Mac is connected to power or disconnected from it
            notify_register_dispatch(kIOPSNotifyPowerSource, &powerSourceToken, .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.update()
                }
            }
        }

        deinit {
            if let settingsObserver = settingsObserver {
                NotificationCenter.default.removeObserver(settingsObserver)
            }
            notify_cancel(powerSourceToken)
            if let assertion = assertion {
                IOPMAssertionRelease(assertion)
            }
        }

        /// Only a power source read as a power adapter counts: one that cannot be read does not.
        private var isOnPowerAdapter: Bool {
            guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else {
                return false
            }
            return source as String == kIOPMACPowerKey
        }

        private func update() {
            let isNeeded = isServerActive && isServerPreventSleep && isOnPowerAdapter
            if isNeeded && assertion == nil {
                var assertion: IOPMAssertionID = .zero
                let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                         IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                         "UTM Server Running" as CFString,
                                                         &assertion)
                if result == kIOReturnSuccess {
                    self.assertion = assertion
                } else {
                    logger.error("Failed to keep this Mac awake for the server: \(result)")
                }
            } else if !isNeeded, let assertion = assertion {
                IOPMAssertionRelease(assertion)
                self.assertion = nil
            }
        }
    }
}

extension UTMRemoteServer {
    class Local: LocalInterface {
        typealias M = UTMRemoteMessageServer

        private enum Activation {
            case pending([CheckedContinuation<Bool, Never>])
            case active
            case rejected
        }

        private let server: UTMRemoteServer
        private weak var client: UTMRemoteServer.Remote?
        private var isAuthenticated: Bool = false
        private let activationLock = NSLock()
        private var activation: Activation = .pending([])

        private var data: UTMData {
            server.data
        }

        fileprivate func activate() {
            activationLock.lock()
            guard case .pending(let waiters) = activation else {
                activationLock.unlock()
                return
            }
            activation = .active
            activationLock.unlock()
            for waiter in waiters {
                waiter.resume(returning: true)
            }
        }

        fileprivate func rejectActivation() {
            activationLock.lock()
            let waiters: [CheckedContinuation<Bool, Never>]
            if case .pending(let pending) = activation {
                waiters = pending
            } else {
                waiters = []
            }
            activation = .rejected
            activationLock.unlock()
            for waiter in waiters {
                waiter.resume(returning: false)
            }
        }

        private func waitForActivation() async -> Bool {
            await withCheckedContinuation { continuation in
                activationLock.lock()
                switch activation {
                case .active:
                    activationLock.unlock()
                    continuation.resume(returning: true)
                case .rejected:
                    activationLock.unlock()
                    continuation.resume(returning: false)
                case .pending(var waiters):
                    waiters.append(continuation)
                    activation = .pending(waiters)
                    activationLock.unlock()
                }
            }
        }

        private func checkAuthenticated() -> Bool {
            activationLock.lock()
            defer {
                activationLock.unlock()
            }
            return isAuthenticated
        }

        private func setAuthenticated(_ value: Bool) {
            activationLock.lock()
            isAuthenticated = value
            activationLock.unlock()
        }

        private func requireClient() throws -> UTMRemoteServer.Remote {
            guard let client = client else {
                throw UTMRemotePeerError.connectionClosed
            }
            return client
        }

        init(server: UTMRemoteServer, client: UTMRemoteServer.Remote) {
            self.server = server
            self.client = client
        }

        func handle(message: M, data: Data) async throws -> Data {
            if message == .serverHandshake {
                return try await _handshake(parameters: .decode(data)).encode()
            }
            guard checkAuthenticated(), await waitForActivation() else {
                throw ServerError.notAuthenticated
            }
            switch message {
            case .serverHandshake:
                return try await _handshake(parameters: .decode(data)).encode()
            case .listVirtualMachines:
                return try await _listVirtualMachines(parameters: .decode(data)).encode()
            case .reorderVirtualMachines:
                return try await _reorderVirtualMachines(parameters: .decode(data)).encode()
            case .getVirtualMachineInformation:
                return try await _getVirtualMachineInformation(parameters: .decode(data)).encode()
            case .getQEMUConfiguration:
                return try await _getQEMUConfiguration(parameters: .decode(data)).encode()
            case .getPackageSize:
                return try await _getPackageSize(parameters: .decode(data)).encode()
            case .getPackageFile:
                return try await _getPackageFile(parameters: .decode(data)).encode()
            case .sendPackageFile:
                return try await _sendPackageFile(parameters: .decode(data)).encode()
            case .deletePackageFile:
                return try await _deletePackageFile(parameters: .decode(data)).encode()
            case .mountGuestToolsOnVirtualMachine:
                return try await _mountGuestToolsOnVirtualMachine(parameters: .decode(data)).encode()
            case .startVirtualMachine:
                return try await _startVirtualMachine(parameters: .decode(data)).encode()
            case .stopVirtualMachine:
                return try await _stopVirtualMachine(parameters: .decode(data)).encode()
            case .restartVirtualMachine:
                return try await _restartVirtualMachine(parameters: .decode(data)).encode()
            case .pauseVirtualMachine:
                return try await _pauseVirtualMachine(parameters: .decode(data)).encode()
            case .resumeVirtualMachine:
                return try await _resumeVirtualMachine(parameters: .decode(data)).encode()
            case .saveSnapshotVirtualMachine:
                return try await _saveSnapshotVirtualMachine(parameters: .decode(data)).encode()
            case .deleteSnapshotVirtualMachine:
                return try await _deleteSnapshotVirtualMachine(parameters: .decode(data)).encode()
            case .restoreSnapshotVirtualMachine:
                return try await _restoreSnapshotVirtualMachine(parameters: .decode(data)).encode()
            case .changePointerTypeVirtualMachine:
                return try await _changePointerTypeVirtualMachine(parameters: .decode(data)).encode()
            case .openDisplay:
                return try await _openDisplay(parameters: .decode(data)).encode()
            case .closeDisplay:
                return try await _closeDisplay(parameters: .decode(data)).encode()
            case .sendDisplayPointer:
                return try await _sendDisplayPointer(parameters: .decode(data)).encode()
            case .sendDisplayScroll:
                return try await _sendDisplayScroll(parameters: .decode(data)).encode()
            case .sendDisplayKey:
                return try await _sendDisplayKey(parameters: .decode(data)).encode()
            case .sendDisplayText:
                return try await _sendDisplayText(parameters: .decode(data)).encode()
            case .configureDisplay:
                return try await _configureDisplay(parameters: .decode(data)).encode()
            case .configureDisplayAudio:
                return try await _configureDisplayAudio(parameters: .decode(data)).encode()
            case .pasteDisplayClipboard:
                return try await _pasteDisplayClipboard(parameters: .decode(data)).encode()
            case .copyDisplayClipboard:
                return try await _copyDisplayClipboard(parameters: .decode(data)).encode()
            case .flClashControl:
                return try await _flClash(parameters: .decode(data)).encode()
            case .sendDisplayKeys:
                return try await _sendDisplayKeys(parameters: .decode(data)).encode()
            }
        }

        @MainActor
        private func findVM(withId id: UUID, allowNotLoaded: Bool = false) throws -> VMData {
            let vm = data.virtualMachines.first(where: { $0.id == id })
            if let vm = vm {
                if let _ = vm.wrapped {
                    return vm
                } else if allowNotLoaded {
                    return vm
                }
            }
            throw UTMRemoteServer.ServerError.notFound(id)
        }

        @MainActor
        private func packageFileHasChanged(for vm: VMData, relativePathComponents: [String]) throws {
            if relativePathComponents.count == 1 && relativePathComponents[0] == kUTMBundleScreenshotFilename {
                try vm.wrapped?.reloadScreenshotFromFile()
            }
        }

        private func _handshake(parameters: M.ServerHandshake.Request) async throws -> M.ServerHandshake.Reply {
            let serverPassword = await server.serverPassword
            var authenticated = false
            if await server.isServerPasswordRequired && !serverPassword.isEmpty {
                if serverPassword == parameters.password {
                    authenticated = true
                }
            } else {
                authenticated = true
            }
            if authenticated {
                setAuthenticated(true)
            }
            return .init(version: UTMRemoteMessageServer.version, isAuthenticated: checkAuthenticated(), capabilities: .current, model: MacDevice.current.model)
        }

        private func _listVirtualMachines(parameters: M.ListVirtualMachines.Request) async throws -> M.ListVirtualMachines.Reply {
            let ids = await Task { @MainActor in
                data.virtualMachines.map({ $0.id })
            }.value
            return .init(ids: ids)
        }

        private func _reorderVirtualMachines(parameters: M.ReorderVirtualMachines.Request) async throws -> M.ReorderVirtualMachines.Reply {
            await Task { @MainActor in
                let vms = data.virtualMachines
                let source = parameters.ids.reduce(into: IndexSet(), { indexSet, id in
                    if let index = vms.firstIndex(where: { $0.id == id }) {
                        indexSet.insert(index)
                    }
                })
                let destination = min(max(0, parameters.offset), vms.count)
                data.listMove(fromOffsets: source, toOffset: destination)
                return .init()
            }.value
        }

        private func _getVirtualMachineInformation(parameters: M.GetVirtualMachineInformation.Request) async throws -> M.GetVirtualMachineInformation.Reply {
            let informations = try await Task { @MainActor in
                try parameters.ids.map { id in
                    let vm = try findVM(withId: id, allowNotLoaded: true)
                    let mountedDrives = vm.registryEntry?.externalDrives.mapValues({ $0.path }) ?? [:]
                    let isTakeoverAllowed = data.vmWindows[vm] is VMRemoteSessionState && (vm.state == .started || vm.state == .paused)
                    let usesFlClash = (vm.wrapped as? any UTMFlClashMachine)?.flClashSettings != nil
                    return M.VirtualMachineInformation(id: vm.id,
                                                       name: vm.detailsTitleLabel,
                                                       path: vm.pathUrl.path,
                                                       isShortcut: vm.isShortcut,
                                                       isSuspended: vm.registryEntry?.isSuspended ?? false,
                                                       isTakeoverAllowed: isTakeoverAllowed,
                                                       // a computer behind a USB KVM is reached as an Apple VM is, through its
                                                       // streamed display, which clients offer only for that backend
                                                       backend: vm.wrapped is UTMQemuVirtualMachine ? .qemu : vm.wrapped is any UTMRemoteDisplayableVirtualMachine ? .apple : .unknown,
                                                       state: vm.wrapped?.state ?? .stopped,
                                                       mountedDrives: mountedDrives,
                                                       usesFlClash: usesFlClash)
                }
            }.value
            return .init(informations: informations)
        }

        private func _getQEMUConfiguration(parameters: M.GetQEMUConfiguration.Request) async throws -> M.GetQEMUConfiguration.Reply {
            let vm = try await findVM(withId: parameters.id)
            if let config = await vm.config as? UTMQemuConfiguration {
                return .init(configuration: config)
            } else {
                throw ServerError.invalidBackend
            }
        }

        private func _getPackageSize(parameters: M.GetPackageSize.Request) async throws -> M.GetPackageSize.Reply {
            let vm = try await findVM(withId: parameters.id)
            let size = await data.computeSize(for: vm)
            return .init(size: size)
        }

        private func _getPackageFile(parameters: M.GetPackageFile.Request) async throws -> M.GetPackageFile.Reply {
            let vm = try await findVM(withId: parameters.id)
            let fm = FileManager.default
            let pathUrl = await vm.pathUrl
            let fileUrl = parameters.relativePathComponents.reduce(pathUrl, { $0.appendingPathComponent($1) })
            guard let lastModified = try fm.attributesOfItem(atPath: fileUrl.path)[.modificationDate] as? Date else {
                throw ServerError.failedToAccessFile
            }
            if let requestLastModified = parameters.lastModified {
                if lastModified.distance(to: requestLastModified).rounded(.towardZero) == 0 {
                    return .init(data: nil, lastModified: lastModified)
                }
            }
            guard let data = fm.contents(atPath: fileUrl.path) else {
                throw ServerError.failedToAccessFile
            }
            return .init(data: data, lastModified: lastModified)
        }

        private func _sendPackageFile(parameters: M.SendPackageFile.Request) async throws -> M.SendPackageFile.Reply {
            let vm = try await findVM(withId: parameters.id)
            let fm = FileManager.default
            let pathUrl = await vm.pathUrl
            let fileUrl = parameters.relativePathComponents.reduce(pathUrl, { $0.appendingPathComponent($1) })
            try? fm.removeItem(at: fileUrl)
            guard fm.createFile(atPath: fileUrl.path, contents: parameters.data, attributes: [.modificationDate: parameters.lastModified]) else {
                throw ServerError.failedToAccessFile
            }
            try await packageFileHasChanged(for: vm, relativePathComponents: parameters.relativePathComponents)
            return .init()
        }

        private func _deletePackageFile(parameters: M.DeletePackageFile.Request) async throws -> M.DeletePackageFile.Reply {
            let vm = try await findVM(withId: parameters.id)
            let fm = FileManager.default
            let pathUrl = await vm.pathUrl
            let fileUrl = parameters.relativePathComponents.reduce(pathUrl, { $0.appendingPathComponent($1) })
            try fm.removeItem(at: fileUrl)
            try await packageFileHasChanged(for: vm, relativePathComponents: parameters.relativePathComponents)
            return .init()
        }

        private func _mountGuestToolsOnVirtualMachine(parameters: M.MountGuestToolsOnVirtualMachine.Request) async throws -> M.MountGuestToolsOnVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            if let wrapped = await vm.wrapped {
                try await data.mountSupportTools(for: wrapped)
            }
            return .init()
        }

        private func _startVirtualMachine(parameters: M.StartVirtualMachine.Request) async throws -> M.StartVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            let serverInfo = try await data.startRemote(vm: vm, options: parameters.options, forClient: try requireClient())
            return .init(serverInfo: serverInfo)
        }

        private func _stopVirtualMachine(parameters: M.StopVirtualMachine.Request) async throws -> M.StopVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            try await vm.wrapped!.stop(usingMethod: parameters.method)
            return .init()
        }

        private func _restartVirtualMachine(parameters: M.RestartVirtualMachine.Request) async throws -> M.RestartVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            try await vm.wrapped!.restart()
            return .init()
        }

        private func _pauseVirtualMachine(parameters: M.PauseVirtualMachine.Request) async throws -> M.PauseVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            try await vm.wrapped!.pause()
            return .init()
        }

        private func _resumeVirtualMachine(parameters: M.ResumeVirtualMachine.Request) async throws -> M.ResumeVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            try await vm.wrapped!.resume()
            return .init()
        }

        private func _saveSnapshotVirtualMachine(parameters: M.SaveSnapshotVirtualMachine.Request) async throws -> M.SaveSnapshotVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            try await vm.wrapped!.saveSnapshot(name: parameters.name)
            return .init()
        }

        private func _deleteSnapshotVirtualMachine(parameters: M.DeleteSnapshotVirtualMachine.Request) async throws -> M.DeleteSnapshotVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            try await vm.wrapped!.deleteSnapshot(name: parameters.name)
            return .init()
        }

        private func _restoreSnapshotVirtualMachine(parameters: M.RestoreSnapshotVirtualMachine.Request) async throws -> M.RestoreSnapshotVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            try await vm.wrapped!.restoreSnapshot(name: parameters.name)
            return .init()
        }

        private func _changePointerTypeVirtualMachine(parameters: M.ChangePointerTypeVirtualMachine.Request) async throws -> M.ChangePointerTypeVirtualMachine.Reply {
            let vm = try await findVM(withId: parameters.id)
            guard let wrapped = await vm.wrapped as? UTMQemuVirtualMachine else {
                throw ServerError.invalidBackend
            }
            try await wrapped.changeInputTablet(parameters.isTabletMode)
            return .init()
        }

        @MainActor
        private func _flClash(parameters: M.FlClashControl.Request) async throws -> M.FlClashControl.Reply {
            let item = try findVM(withId: parameters.id)
            guard let machine = item.wrapped as? any UTMFlClashMachine,
                  machine.state == .started, machine.flClashSettings != nil else { throw ServerError.invalidBackend }
            return try await machine.flClashControl(parameters.action)
        }

        private func _openDisplay(parameters: M.OpenDisplay.Request) async throws -> M.OpenDisplay.Reply {
            let vm = try await findVM(withId: parameters.id)
            return try await requireClient().openDisplay(of: vm, request: parameters)
        }

        private func _closeDisplay(parameters: M.CloseDisplay.Request) async throws -> M.CloseDisplay.Reply {
            await (try requireClient()).closeDisplay(of: parameters.id)
            return .init()
        }

        private func _sendDisplayPointer(parameters: M.SendDisplayPointer.Request) async throws -> M.SendDisplayPointer.Reply {
            try await requireClient().displaySession(of: parameters.id).movePointer(parameters)
            return .init()
        }

        private func _sendDisplayScroll(parameters: M.SendDisplayScroll.Request) async throws -> M.SendDisplayScroll.Reply {
            try await requireClient().displaySession(of: parameters.id).scroll(parameters)
            return .init()
        }

        private func _sendDisplayKey(parameters: M.SendDisplayKey.Request) async throws -> M.SendDisplayKey.Reply {
            try await requireClient().displaySession(of: parameters.id).press(parameters)
            return .init()
        }

        private func _sendDisplayText(parameters: M.SendDisplayText.Request) async throws -> M.SendDisplayText.Reply {
            try await requireClient().displaySession(of: parameters.id).type(parameters.text)
            return .init()
        }

        private func _configureDisplay(parameters: M.ConfigureDisplay.Request) async throws -> M.ConfigureDisplay.Reply {
            .init(diagnostics: try await requireClient().displaySession(of: parameters.id).configure(parameters))
        }

        private func _configureDisplayAudio(parameters: M.ConfigureDisplayAudio.Request) async throws -> M.ConfigureDisplayAudio.Reply {
            .init(unavailableReason: try await requireClient().displaySession(of: parameters.id).setAudio(isEnabled: parameters.isEnabled))
        }

        private func _pasteDisplayClipboard(parameters: M.PasteDisplayClipboard.Request) async throws -> M.PasteDisplayClipboard.Reply {
            .init(unavailableReason: try await requireClient().displaySession(of: parameters.id).paste(parameters.text, pastes: parameters.pastes))
        }

        private func _copyDisplayClipboard(parameters: M.CopyDisplayClipboard.Request) async throws -> M.CopyDisplayClipboard.Reply {
            .init(unavailableReason: try await requireClient().displaySession(of: parameters.id).copy())
        }

        private func _sendDisplayKeys(parameters: M.SendDisplayKeys.Request) async throws -> M.SendDisplayKeys.Reply {
            try await requireClient().displaySession(of: parameters.id).press(parameters)
            return .init()
        }
    }
}

extension UTMRemoteServer {
    class Remote: Identifiable {
        typealias M = UTMRemoteMessageClient
        fileprivate(set) var peer: UTMRemotePeer<UTMRemoteMessageServer>!
        fileprivate let connection: NWConnection
        fileprivate var establishedGeneration: UInt64 = 0
        let id = UUID()
        /// Displays of Apple virtual machines this client has open, by virtual machine
        @MainActor private var displaySessions: [UUID: UTMRemoteDisplaySession] = [:]

        fileprivate init(connection: NWConnection) {
            self.connection = connection
        }

        @MainActor
        private func closeDisplaySessions() {
            for session in displaySessions.values {
                session.close(reason: NSLocalizedString("The client disconnected.", comment: "UTMRemoteServer"), notifyClient: false)
            }
            displaySessions.removeAll()
        }

        func close() {
            peer.close()
            Task { @MainActor in
                closeDisplaySessions()
            }
        }

        func closeAndWait() async {
            peer.close()
            await closeDisplaySessions()
        }

        @MainActor
        fileprivate func openDisplay(of vm: VMData, request: UTMRemoteMessageServer.OpenDisplay.Request) throws -> UTMRemoteMessageServer.OpenDisplay.Reply {
            guard let wrapped = vm.wrapped as? any UTMRemoteDisplayableVirtualMachine else {
                throw UTMRemoteDisplayError.notAppleVirtualMachine
            }
            closeDisplay(of: vm.id)
            let isRelayed = UTMRemoteRelaySession.session(of: connection) != nil
            let session = try UTMRemoteDisplaySession(vm: wrapped, id: vm.id, request: request, peer: peer, isRelayed: isRelayed) { [weak self] session in
                if self?.displaySessions[session.vmID] === session {
                    self?.displaySessions.removeValue(forKey: session.vmID)
                }
            }
            displaySessions[vm.id] = session
            session.start()
            return session.format
        }

        @MainActor
        fileprivate func closeDisplay(of id: UUID) {
            displaySessions.removeValue(forKey: id)?.close(reason: NSLocalizedString("The client closed the display.", comment: "UTMRemoteServer"), notifyClient: false)
        }

        @MainActor
        fileprivate func displaySession(of id: UUID) throws -> UTMRemoteDisplaySession {
            guard let session = displaySessions[id] else {
                throw UTMRemoteDisplayError.notOpen
            }
            return session
        }

        func handshake() async throws {
            guard try await _handshake(parameters: .init(version: UTMRemoteMessageClient.version)).version == UTMRemoteMessageClient.version else {
                throw ServerError.versionMismatch
            }
        }

        func listHasChanged(ids: [UUID]) async throws {
            try await _listHasChanged(parameters: .init(ids: ids))
        }

        func qemuConfigurationHasChanged(id: UUID, configuration: UTMQemuConfiguration) async throws {
            try await _qemuConfigurationHasChanged(parameters: .init(id: id, configuration: configuration))
        }

        func mountedDrivesHasChanged(id: UUID, mountedDrives: [String: String]) async throws {
            try await _mountedDrivesHasChanged(parameters: .init(id: id, mountedDrives: mountedDrives))
        }

        func virtualMachine(id: UUID, didTransitionToState state: UTMVirtualMachineState, isTakeoverAllowed: Bool) async throws {
            try await _virtualMachineDidTransition(parameters: .init(id: id, state: state, isTakeoverAllowed: isTakeoverAllowed))
        }

        func virtualMachine(id: UUID, didErrorWithMessage message: String) async throws {
            try await _virtualMachineDidError(parameters: .init(id: id, errorMessage: message))
        }

        private func _handshake(parameters: M.ClientHandshake.Request) async throws -> M.ClientHandshake.Reply {
            try await M.ClientHandshake.send(parameters, to: peer)
        }

        @discardableResult
        private func _listHasChanged(parameters: M.ListHasChanged.Request) async throws -> M.ListHasChanged.Reply {
            try await M.ListHasChanged.send(parameters, to: peer)
        }

        @discardableResult
        private func _qemuConfigurationHasChanged(parameters: M.QEMUConfigurationHasChanged.Request) async throws -> M.QEMUConfigurationHasChanged.Reply {
            try await M.QEMUConfigurationHasChanged.send(parameters, to: peer)
        }

        @discardableResult
        private func _mountedDrivesHasChanged(parameters: M.MountedDrivesHasChanged.Request) async throws -> M.MountedDrivesHasChanged.Reply {
            try await M.MountedDrivesHasChanged.send(parameters, to: peer)
        }

        @discardableResult
        private func _virtualMachineDidTransition(parameters: M.VirtualMachineDidTransition.Request) async throws -> M.VirtualMachineDidTransition.Reply {
            try await M.VirtualMachineDidTransition.send(parameters, to: peer)
        }

        @discardableResult
        private func _virtualMachineDidError(parameters: M.VirtualMachineDidError.Request) async throws -> M.VirtualMachineDidError.Reply {
            try await M.VirtualMachineDidError.send(parameters, to: peer)
        }
    }
}

extension UTMRemoteServer {
    enum ServerError: LocalizedError {
        case silentError(Error)
        case natReservationMismatch(Int)
        case notAuthenticated
        case versionMismatch
        case notFound(UUID)
        case invalidBackend
        case failedToAccessFile

        var errorDescription: String? {
            switch self {
            case .silentError(let error):
                return error.localizedDescription
            case .natReservationMismatch(let port):
                return String.localizedStringWithFormat(NSLocalizedString("Cannot reserve port %d for external access from NAT. Make sure no other device on the network has reserved it.", comment: "UTMRemoteServer"), port)
            case .notAuthenticated:
                return NSLocalizedString("Not authenticated.", comment: "UTMRemoteServer")
            case .versionMismatch:
                return NSLocalizedString("The client interface version does not match the server.", comment: "UTMRemoteServer")
            case .notFound(let id):
                return String.localizedStringWithFormat(NSLocalizedString("Cannot find VM with ID: %@", comment: "UTMRemoteServer"), id.uuidString)
            case .invalidBackend:
                return NSLocalizedString("Invalid backend.", comment: "UTMRemoteServer")
            case .failedToAccessFile:
                return NSLocalizedString("Failed to access file.", comment: "UTMRemoteServer")
            }
        }
    }
}

extension Connection {
    var fingerprint: [UInt8]? {
        if let session = UTMRemoteRelaySession.session(of: connection) {
            return session.peerFingerprint
        }
        return peerCertificateChain.first?.fingerprint()
    }
}
