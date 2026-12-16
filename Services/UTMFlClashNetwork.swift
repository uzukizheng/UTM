// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Virtualization

enum UTMFlClashError: LocalizedError {
    case extraNetwork
    case missingProfile
    case invalidProfile
    case unavailable

    var errorDescription: String? {
        switch self {
        case .extraNetwork:
            return NSLocalizedString("FlClash requires a single network adapter. Remove the other adapters before saving.", comment: "FlClash")
        case .missingProfile:
            return NSLocalizedString("Select a readable FlClash YAML profile in Network settings.", comment: "FlClash")
        case .invalidProfile:
            return NSLocalizedString("FlClash could not load this profile. Check the YAML, rule mode, rules and proxy names.", comment: "FlClash")
        case .unavailable:
            return NSLocalizedString("The FlClash network could not start. No other network was connected.", comment: "FlClash")
        }
    }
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
        // Loading a profile can block on provider setup. Do not occupy a cooperative
        // executor thread while the engine starts.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .default).async(qos: .default, flags: .enforceQoS) {
                continuation.resume(with: Result {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                        throw UTMFlClashError.missingProfile
                    }
                    return try UTMFlClashNetwork(profile: data, macAddress: network.macAddress)
                })
            }
        }
    }

    private init(profile: Data, macAddress: String) throws {
        let mac = macAddress.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6, VZMACAddress(string: macAddress) != nil else {
            throw UTMFlClashError.unavailable
        }
        var session: OpaquePointer?
        let descriptor = profile.withUnsafeBytes { bytes in
            utm_flclash_start(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, mac, &session)
        }
        guard descriptor >= 0, let session = session else {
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
