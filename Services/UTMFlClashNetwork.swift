// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Virtualization

enum UTMFlClashError: LocalizedError {
    case backup
    case webDAV
    case diagnostics
    case invalidOverrides
    case customArguments
    case extraNetwork
    case tcpSerial
    case invalidSubnet
    case subnetConflict
    case noFreeSubnet
    case hostNetworks
    case missingProfile
    case invalidProfile
    case localOnly
    case remoteResources
    case unavailable
    case staleSelection
    case rejectedSelection
    case busy
    case invalidSubscription
    case download
    case tooLarge
    case storage
    case inUse

    var errorDescription: String? {
        switch self {
        case .backup:
            return NSLocalizedString("Check the backup password and file. Backups must be under 64 MB.", comment: "FlClash")
        case .webDAV:
            return NSLocalizedString("WebDAV transfer failed. Check the HTTPS file URL, account and permissions.", comment: "FlClash")
        case .diagnostics:
            return NSLocalizedString("FlClash could not complete this request. Check the active profile and try again.", comment: "FlClash")
        case .invalidOverrides:
            return NSLocalizedString("Check the custom rules, YAML sections, script and target names. The changes were not applied.", comment: "FlClash")
        case .customArguments:
            return NSLocalizedString("FlClash allows only the Linux kernel command line (-append) in custom QEMU arguments. Remove other arguments that could add network adapters.", comment: "FlClash")
        case .extraNetwork:
            return NSLocalizedString("FlClash requires a single network adapter. Remove the other adapters before saving.", comment: "FlClash")
        case .tcpSerial:
            return NSLocalizedString("FlClash does not allow TCP serial ports because they bypass virtual machine network routing. Change the serial port mode before saving.", comment: "FlClash")
        case .invalidSubnet:
            return NSLocalizedString("Enter a private IPv4 /30 network address, such as 192.168.126.0/30.", comment: "FlClash")
        case .subnetConflict:
            return NSLocalizedString("The FlClash subnet overlaps a Mac network or route. Choose Automatic or a different private /30.", comment: "FlClash")
        case .noFreeSubnet:
            return NSLocalizedString("No free private IPv4 /30 subnet is available. Check the Mac’s networks and VPN routes.", comment: "FlClash")
        case .hostNetworks:
            return NSLocalizedString("Unable to check the Mac’s IPv4 networks for conflicts. Try again before starting this VM.", comment: "FlClash")
        case .missingProfile:
            return NSLocalizedString("Select a readable FlClash YAML profile in Network settings.", comment: "FlClash")
        case .localOnly:
            return NSLocalizedString("Local profiles only. Select a local YAML file or create a profile for this VM. Saved subscriptions are blocked.", comment: "FlClash")
        case .remoteResources:
            return NSLocalizedString("This VM only accepts local rules and nodes. Remove external providers and GeoSite, GeoIP or ASN database rules.", comment: "FlClash")
        case .invalidProfile:
            return NSLocalizedString("FlClash could not load this profile. Check the YAML, rule mode, rules and proxy names.", comment: "FlClash")
        case .staleSelection:
            return NSLocalizedString("A saved FlClash node is unavailable. Review the selection in Network settings.", comment: "FlClash")
        case .rejectedSelection:
            return NSLocalizedString("The node is no longer available. Refresh the list and try again.", comment: "FlClash")
        case .busy:
            return NSLocalizedString("Another network change is in progress.", comment: "FlClash")
        case .invalidSubscription:
            return NSLocalizedString("Enter a name and a valid HTTP or HTTPS subscription URL.", comment: "FlClash")
        case .download:
            return NSLocalizedString("Subscription download failed. Check the address and network.", comment: "FlClash")
        case .tooLarge:
            return NSLocalizedString("The subscription exceeds 16 MB.", comment: "FlClash")
        case .inUse:
            return NSLocalizedString("Switch profiles and save your changes before deleting this subscription.", comment: "FlClash")
        case .storage:
            return NSLocalizedString("Could not save the subscription on this Mac.", comment: "FlClash")
        case .unavailable:
            return NSLocalizedString("The FlClash network could not start. No other network was connected.", comment: "FlClash")
        }
    }
}

// The session is immutable after creation. Rust owns its worker until deinit.
final class UTMFlClashNetwork: @unchecked Sendable {
    private let session: OpaquePointer
    let fileHandle: FileHandle
    let initialRevision: FileRevision?
    let subnet: UTMFlClashSubnet

    struct FileRevision: Equatable, Sendable {
        let modified: Date
        let size: UInt64
        let inode: UInt64
    }

    @MainActor var attachment: VZFileHandleNetworkDeviceAttachment {
        VZFileHandleNetworkDeviceAttachment(fileHandle: fileHandle)
    }

    static func start(for networks: [UTMAppleConfigurationNetwork], vmID: UUID? = nil) async throws -> UTMFlClashNetwork? {
        guard let network = try UTMAppleConfigurationNetwork.flClashAdapter(in: networks) else {
            return nil
        }
        return try await start(settings: network.flClashSettings, macAddress: network.macAddress, vmID: vmID)
    }

    static func start(settings: UTMFlClashSettings, macAddress: String, vmID: UUID?) async throws -> UTMFlClashNetwork {
        guard let url = settings.flClashProfileURL else {
            throw UTMFlClashError.missingProfile
        }
        return try await background {
            let subnet = try UTMFlClashSubnet.resolve(settings.ipv4Subnet)
            let revision = fileRevision(url)
            let edits = try vmID.map(UTMFlClashOverrides.read) ?? .init()
            let source = try edits.source(for: url, vmID: vmID)
            let data = try readProfile(url, allowRemote: source.allowRemote)
            return try UTMFlClashNetwork(profile: edits.applying(to: data), macAddress: macAddress,
                                        selections: settings.flClashSelections, revision: revision, privacy: edits.privacy,
                                        source: source, subnet: subnet)
        }
    }

    static func readProfile(_ url: URL, allowRemote: Bool = false) throws -> Data {
        guard url.isFileURL else { throw UTMFlClashError.localOnly }
        if UTMFlClashSubscription.isManaged(url) {
            let document = try UTMFlClashSubscription.read(url)
            guard allowRemote || document.subscription.address == nil else { throw UTMFlClashError.localOnly }
            return document.content
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            throw UTMFlClashError.missingProfile
        }
        return data
    }

    /// An editor may replace the file atomically, preserving its timestamp.
    static func fileRevision(_ url: URL) -> FileRevision? {
        guard !UTMFlClashSubscription.isManaged(url) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return FileRevision(modified: modified, size: size.uint64Value, inode: inode.uint64Value)
    }

    // Provider setup and a fallback group's health check can wait for network I/O.
    static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .default).async(qos: .default, flags: .enforceQoS) {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    static func decode<T: Decodable>(_ result: UnsafeMutablePointer<CChar>?, error: UTMFlClashError) throws -> T {
        guard let result = result else { throw error }
        defer { utm_flclash_free(result) }
        return try JSONDecoder().decode(T.self, from: Data(bytes: result, count: strlen(result)))
    }

    static func preview(_ url: URL, vmID: UUID? = nil) async throws -> [UTMFlClashGroup] {
        try await background {
            let edits = try vmID.map(UTMFlClashOverrides.read) ?? .init()
            let source = try edits.source(for: url, vmID: vmID)
            let data = try edits.applying(to: readProfile(url, allowRemote: source.allowRemote))
            if !source.allowRemote { try checkLocal(data) }
            return try data.withUnsafeBytes { bytes in
                try decode(utm_flclash_preview(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count), error: .invalidProfile)
            }
        }
    }

    func groups() async throws -> [UTMFlClashGroup] {
        try await Self.background { [self] in
            try Self.decode(utm_flclash_nodes(session, nil, nil, false), error: .unavailable)
        }
    }

    func select(group: String, node: String) async throws -> [UTMFlClashGroup] {
        try await Self.background { [self] in
            try Self.decode(utm_flclash_nodes(session, group, node, false), error: .rejectedSelection)
        }
    }

    func delay(group: String, node: String) async throws -> Int {
        try await Self.background { [self] in
            try Self.decode(utm_flclash_nodes(session, group, node, true), error: .rejectedSelection)
        }
    }

    static func checkLocal(_ data: Data) throws {
        let status = data.withUnsafeBytes { utm_flclash_check_local($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        if status == -4 { throw UTMFlClashError.remoteResources }
        guard status == 0 else { throw UTMFlClashError.invalidProfile }
    }

    static func normalizeSubscription(_ data: Data, localOnly: Bool) async throws -> Data {
        try await background {
            if localOnly { try checkLocal(data) }
            let text: String = try data.withUnsafeBytes { bytes in
                try decode(utm_flclash_subscription(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count), error: .invalidProfile)
            }
            return Data(text.utf8)
        }
    }

    func reload(_ data: Data, selections: [String: String], privacy: UTMFlClashProtection = .init(), source: UTMFlClashSource = .init()) async throws {
        try await Self.background { [self] in
            let picks = String(decoding: try JSONEncoder().encode(selections), as: UTF8.self)
            let policy = try privacy.encoded()
            let result = data.withUnsafeBytes { bytes in
                utm_flclash_reload(session, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, picks, policy, source)
            }
            switch result {
            case 0: return
            case -1: throw UTMFlClashError.invalidProfile
            case -3: throw UTMFlClashError.staleSelection
            case -4: throw UTMFlClashError.remoteResources
            default: throw UTMFlClashError.unavailable
            }
        }
    }

    func inspect<T: Decodable & Sendable>(_ action: String, name: String = "", kind: String = "") async throws -> T {
        try await Self.background { [self] in
            let command = ["action": action, "name": name, "kind": kind]
            let text = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
            return try Self.decode(utm_flclash_monitor(session, text), error: .diagnostics)
        }
    }

    func connections() async throws -> UTMFlClashConnections {
        try await Self.background { [self] in
            try Self.decode(utm_flclash_connections(session), error: .unavailable)
        }
    }

    func disconnect(_ id: UInt64?) async throws -> Int64 {
        try await Self.background { [self] in
            guard id != 0 else { throw UTMFlClashError.unavailable }
            let count = utm_flclash_disconnect(session, id ?? 0)
            guard count >= 0 else { throw UTMFlClashError.unavailable }
            return count
        }
    }

    private init(profile: Data, macAddress: String, selections: [String: String], revision: FileRevision?, privacy: UTMFlClashProtection, source: UTMFlClashSource, subnet: UTMFlClashSubnet) throws {
        self.subnet = subnet
        initialRevision = revision
        let mac = macAddress.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6, VZMACAddress(string: macAddress) != nil else {
            throw UTMFlClashError.unavailable
        }
        let picks = String(decoding: try JSONEncoder().encode(selections), as: UTF8.self)
        var session: OpaquePointer?
        let policy = try privacy.encoded()
        let descriptor = profile.withUnsafeBytes { bytes in
            utm_flclash_start(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, mac, subnet.network, picks, policy, source, &session)
        }
        guard descriptor >= 0, let session = session else {
            if descriptor == -4 { throw UTMFlClashError.remoteResources }
            if descriptor == -3 { throw UTMFlClashError.staleSelection }
            throw descriptor == -1 ? UTMFlClashError.invalidProfile : UTMFlClashError.unavailable
        }
        self.session = session
        self.fileHandle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    deinit {
        // Engine shutdown can wait for pending connections. Keep it off the VM and UI queues.
        let session = session
        DispatchQueue.global(qos: .utility).async {
            utm_flclash_stop(session)
        }
    }
}
