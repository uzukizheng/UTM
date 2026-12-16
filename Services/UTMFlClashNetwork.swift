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

// The session is immutable after creation. Rust owns its worker until deinit.
final class UTMFlClashNetwork: @unchecked Sendable {
    private let session: OpaquePointer
    private let fileHandle: FileHandle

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
            try UTMFlClashNetwork(profile: readProfile(url), macAddress: network.macAddress, selections: network.flClashSelections)
        }
    }

    private static func readProfile(_ url: URL) throws -> Data {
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

    // Provider setup and a fallback group's health check can wait for network I/O.
    private static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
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

    private init(profile: Data, macAddress: String, selections: [String: String]) throws {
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
