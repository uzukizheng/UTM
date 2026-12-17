// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

struct UTMFlClashProtection: Codable, Equatable, Sendable {
    var dns = true
    var webRTC = true
    var proxy = ""
    // Optional so pre-whitelist profiles and encrypted backups still decode.
    private var hostDomains: String?

    var hostDomainList: String {
        get { hostDomains ?? "" }
        set { hostDomains = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : newValue }
    }

    var validHostDomains: Bool {
        !hostDomainList.contains("\0") && utm_flclash_valid_host_domains(hostDomainList)
    }

    var hostDomainEntries: [String] {
        hostDomainList.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "，" }).map(String.init)
    }

    mutating func addHostDomains(_ candidates: [String]) {
        var entries = hostDomainEntries
        var seen = Set(entries.map { $0.lowercased() })
        for candidate in candidates where seen.insert(candidate.lowercased()).inserted {
            entries.append(candidate)
        }
        hostDomainList = entries.joined(separator: "\n")
    }

    func encoded() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

/// This machine's edits survive profile changes. Never include secrets in the VM bundle or registry.
struct UTMFlClashOverrides: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable {
        case rule, global, direct
    }

    // Older overrides and backups have no protection key. A missing value
    // always uses the protected defaults, including on a newly created VM.
    private var protection: UTMFlClashProtection?
    var privacy: UTMFlClashProtection {
        get { protection ?? .init() }
        set { protection = newValue == .init() ? nil : newValue }
    }

    var mode = Mode.rule
    var target = ""
    var rules: [String] = []
    var nodes = ""
    var groups = ""
    var dns = ""
    var settings = ""
    var script = ""

    struct Result: Decodable, Sendable {
        let text: String
        let targets: [String]
        let dnsTarget: String?
        let directDomains: [String]
    }

    static func file(_ id: UUID) -> URL {
        UTMFlClashSubscription.directory(id).appendingPathComponent("Overrides.plist")
    }

    static func read(_ id: UUID) throws -> Self {
        do {
            return try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: file(id)))
        } catch CocoaError.fileReadNoSuchFile {
            return Self()
        } catch {
            throw UTMFlClashError.invalidOverrides
        }
    }

    func stage(for id: UUID) throws -> URL {
        try UTMFlClashSubscription.stagePrivate(PropertyListEncoder().encode(self), for: id)
    }

    func compose(_ data: Data) throws -> Result {
        let edits = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        return try data.withUnsafeBytes { bytes in
            let result = utm_flclash_compose(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, edits)
            return try UTMFlClashNetwork.decode(result, error: .invalidOverrides)
        }
    }

    /// Local files and private copies are user-controlled. A refreshed
    /// subscription can only inherit the VM's own prepended rules.
    func source(for url: URL, vmID: UUID?, isSubscription: Bool? = nil, localOnly: Bool? = nil) throws -> UTMFlClashSource {
        guard url.isFileURL else { throw UTMFlClashError.localOnly }
        let restricted = localOnly ?? UTMFlClashProfiles.localOnly(for: vmID)
        var remote = false
        if UTMFlClashSubscription.isManaged(url) {
            guard let vmID, UTMFlClashSubscription.identifier(url, for: vmID) != nil else { throw UTMFlClashError.missingProfile }
            remote = try isSubscription ?? (UTMFlClashSubscription.read(url).subscription.address != nil)
        }
        guard !restricted || !remote else { throw UTMFlClashError.localOnly }
        return UTMFlClashSource(trustedRules: remote ? (mode == .rule ? rules.count : 0) : .max,
                                allowRemote: !restricted, subscription: remote)
    }

    func applying(to data: Data) throws -> Data {
        var profileEdits = self
        profileEdits.protection = nil
        if profileEdits == Self() { return data }
        return Data(try compose(data).text.utf8)
    }

    static func rule(kind: String, value: String, target: String, noResolve: Bool) throws -> String {
        var payload = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: ",\r\n\0")
        guard !destination.isEmpty, !payload.isEmpty, payload.rangeOfCharacter(from: forbidden) == nil,
              destination.rangeOfCharacter(from: forbidden) == nil else { throw UTMFlClashError.invalidOverrides }
        let isNetwork = kind == "IP-CIDR" || kind == "IP-CIDR6"
        if isNetwork && !payload.contains("/") { payload += kind == "IP-CIDR" ? "/32" : "/128" }
        return [kind, payload, destination].joined(separator: ",") + (noResolve && isNetwork ? ",no-resolve" : "")
    }
}

@MainActor
extension UTMFlClashProfiles {
    func saveOverrides(_ settings: UTMFlClashOverrides, source: URL, reset: Bool) async throws {
        let id = vmID
        let (content, staged) = try await UTMFlClashNetwork.background {
            let origin = try settings.source(for: source, vmID: id)
            let data = try UTMFlClashNetwork.readProfile(source, allowRemote: origin.allowRemote)
            let result = try settings.compose(data)
            if !origin.allowRemote { try UTMFlClashNetwork.checkLocal(Data(result.text.utf8)) }
            return (data, try settings.stage(for: id))
        }
        defer { try? FileManager.default.removeItem(at: staged) }
        try Task.checkCancellation()
        if let vm = vm {
            guard activeURL == source else { throw UTMFlClashError.busy }
            try await vm.applyFlClashProfile(source, data: content, reset: reset, staged: staged, overrides: settings)
        } else {
            try Subscription.publish(staged, to: UTMFlClashOverrides.file(id))
        }
    }
}
