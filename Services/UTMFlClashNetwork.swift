// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Virtualization

enum UTMFlClashError: LocalizedError {
    case extraNetwork
    case missingProfile
    case invalidProfile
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
        case .extraNetwork:
            return NSLocalizedString("FlClash requires a single network adapter. Remove the other adapters before saving.", comment: "FlClash")
        case .missingProfile:
            return NSLocalizedString("Select a readable FlClash YAML profile in Network settings.", comment: "FlClash")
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

struct UTMFlClashGroup: Decodable, Identifiable {
    struct Node: Decodable, Identifiable {
        let name: String
        let kind: String
        var id: String { name }
    }

    let name: String
    let kind: String
    let current: String?
    let fixed: String?
    let providers: Bool
    let nodes: [Node]
    var id: String { name }
    var isAutomatic: Bool { ["URLTest", "Fallback", "Smart"].contains(kind) }
    var canSelect: Bool { kind == "Selector" || isAutomatic }
}

struct UTMFlClashConnections: Decodable {
    struct Row: Identifiable, Decodable {
        let id: UInt64
        let network: String
        let source: String
        let host: String
        let ip: String?
        let port: Int
        let rule: String
        let payload: String
        let chain: [String]
        let started: TimeInterval
        let upload: Int64
        let download: Int64

        var destination: String { "\(host.isEmpty ? ip ?? "–" : host):\(port)" }
        var route: String { chain.joined(separator: " → ") }
        var match: String { payload.isEmpty ? rule : "\(rule) · \(payload)" }
    }

    let rows: [Row]
    let upload: Int64
    let download: Int64
}

// The session is immutable after creation. Rust owns its worker until deinit.
final class UTMFlClashNetwork: @unchecked Sendable {
    private let session: OpaquePointer
    private let fileHandle: FileHandle
    let initialRevision: FileRevision?

    struct FileRevision: Equatable, Sendable {
        let modified: Date
        let size: UInt64
        let inode: UInt64
    }

    @MainActor var attachment: VZFileHandleNetworkDeviceAttachment {
        VZFileHandleNetworkDeviceAttachment(fileHandle: fileHandle)
    }

    static func start(for networks: [UTMAppleConfigurationNetwork]) async throws -> UTMFlClashNetwork? {
        guard let network = try UTMAppleConfigurationNetwork.flClashAdapter(in: networks) else {
            return nil
        }
        guard let url = network.flClashProfileURL else {
            throw UTMFlClashError.missingProfile
        }
        return try await background {
            let revision = fileRevision(url)
            return try UTMFlClashNetwork(profile: readProfile(url), macAddress: network.macAddress,
                                        selections: network.flClashSelections, revision: revision)
        }
    }

    static func readProfile(_ url: URL) throws -> Data {
        if UTMFlClashSubscription.isManaged(url) {
            return try UTMFlClashSubscription.read(url).content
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

    private static func decode<T: Decodable>(_ result: UnsafeMutablePointer<CChar>?, error: UTMFlClashError) throws -> T {
        guard let result = result else { throw error }
        defer { utm_flclash_free(result) }
        return try JSONDecoder().decode(T.self, from: Data(bytes: result, count: strlen(result)))
    }

    static func preview(_ url: URL) async throws -> [UTMFlClashGroup] {
        try await background {
            try readProfile(url).withUnsafeBytes { bytes in
                try decode(utm_flclash_preview(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count), error: .invalidProfile)
            }
        }
    }

    func groups() async throws -> [UTMFlClashGroup] {
        try await Self.background { [self] in
            try Self.decode(utm_flclash_nodes(session, nil, nil, false, false), error: .unavailable)
        }
    }

    func select(group: String, node: String, reconnect: Bool) async throws -> [UTMFlClashGroup] {
        try await Self.background { [self] in
            try Self.decode(utm_flclash_nodes(session, group, node, reconnect, false), error: .rejectedSelection)
        }
    }

    func delay(group: String, node: String) async throws -> Int {
        try await Self.background { [self] in
            try Self.decode(utm_flclash_nodes(session, group, node, false, true), error: .rejectedSelection)
        }
    }

    static func normalizeSubscription(_ data: Data) async throws -> Data {
        try await background {
            let text: String = try data.withUnsafeBytes { bytes in
                try decode(utm_flclash_subscription(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count), error: .invalidProfile)
            }
            return Data(text.utf8)
        }
    }

    func reload(_ data: Data, selections: [String: String]) async throws {
        try await Self.background { [self] in
            let picks = String(decoding: try JSONEncoder().encode(selections), as: UTF8.self)
            let result = data.withUnsafeBytes { bytes in
                utm_flclash_reload(session, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, picks)
            }
            switch result {
            case 0: return
            case -1: throw UTMFlClashError.invalidProfile
            case -3: throw UTMFlClashError.staleSelection
            default: throw UTMFlClashError.unavailable
            }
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

    private init(profile: Data, macAddress: String, selections: [String: String], revision: FileRevision?) throws {
        initialRevision = revision
        let mac = macAddress.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6, VZMACAddress(string: macAddress) != nil else {
            throw UTMFlClashError.unavailable
        }
        let picks = String(decoding: try JSONEncoder().encode(selections), as: UTF8.self)
        var session: OpaquePointer?
        let descriptor = profile.withUnsafeBytes { bytes in
            utm_flclash_start(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, mac, picks, &session)
        }
        guard descriptor >= 0, let session = session else {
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
