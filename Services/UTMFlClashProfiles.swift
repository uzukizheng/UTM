// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A private, per-VM cache. Only an identifier goes into the registry. Subscription
/// URLs may contain credentials, so neither the URL nor the response belongs in a VM export.
struct UTMFlClashSubscription: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var address: URL?
    var intervalHours: Int
    var updated: Date
    var usage: Usage?

    struct Usage: Codable, Equatable, Sendable {
        let used: Int64
        let total: Int64?
        let expires: Date?

        init?(_ header: String?) {
            guard let text = header else { return nil }
            var values: [String: Int64] = [:]
            for part in text.split(separator: ";") {
                let fields = part.split(separator: "=", maxSplits: 1)
                guard fields.count == 2,
                      let n = Int64(fields[1].trimmingCharacters(in: .whitespaces)), n >= 0 else { continue }
                values[fields[0].trimmingCharacters(in: .whitespaces).lowercased()] = n
            }
            guard values.keys.contains(where: { ["upload", "download", "total", "expire"].contains($0) }) else { return nil }
            let (sum, overflow) = (values["upload"] ?? 0).addingReportingOverflow(values["download"] ?? 0)
            guard !overflow else { return nil }
            used = sum
            total = values["total"].flatMap { $0 > 0 ? $0 : nil }
            expires = values["expire"].flatMap { $0 > 0 && $0 < 253402300800 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
        }
    }

    struct Download: Sendable {
        let content: Data
        let usage: Usage?
    }

    struct Document: Codable {
        let subscription: UTMFlClashSubscription
        let content: Data
    }

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FlClash/Subscriptions", isDirectory: true)
    }

    static func directory(_ vmID: UUID) -> URL {
        root.appendingPathComponent(vmID.uuidString, isDirectory: true)
    }

    static func file(_ id: UUID, for vmID: UUID) -> URL {
        directory(vmID).appendingPathComponent(id.uuidString).appendingPathExtension("flprofile")
    }

    static func isManaged(_ url: URL) -> Bool {
        url.pathExtension == "flprofile" && url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path
    }

    static func identifier(_ url: URL?, for vmID: UUID) -> UUID? {
        guard let url = url, isManaged(url),
              let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
              file(id, for: vmID).path == url.path else { return nil }
        return id
    }

    static func read(_ url: URL) throws -> Document {
        guard isManaged(url),
              let document = try? PropertyListDecoder().decode(Document.self, from: Data(contentsOf: url)),
              document.subscription.id.uuidString == url.deletingPathExtension().lastPathComponent else {
            throw UTMFlClashError.missingProfile
        }
        return document
    }

    static func list(for vmID: UUID) throws -> [Self] {
        let dir = directory(vmID)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { identifier($0, for: vmID) != nil }
            .compactMap { try? read($0).subscription }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func stage(content: Data, for vmID: UUID) throws -> URL {
        try Self.stagePrivate(PropertyListEncoder().encode(Document(subscription: self, content: content)), for: vmID)
    }

    static func stagePrivate(_ data: Data, for vmID: UUID) throws -> URL {
        let directory = Self.directory(vmID)
        let temporary = directory.appendingPathComponent("." + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            return temporary
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw UTMFlClashError.storage
        }
    }

    static func publish(_ temporary: URL, to file: URL) throws {
        guard temporary.deletingLastPathComponent() == file.deletingLastPathComponent(),
              isManaged(file) || (file.lastPathComponent == "Overrides.plist" && file.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path),
              rename(temporary.path, file.path) == 0 else { throw UTMFlClashError.storage }
    }

    static func validAddress(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty else { return false }
        return url.user == nil && url.password == nil
    }

    func isDue(at now: Date) -> Bool {
        address != nil && intervalHours > 0 && now.timeIntervalSince(updated) >= TimeInterval(intervalHours) * 3600
    }

    static func download(_ url: URL, configuration: URLSessionConfiguration = .ephemeral) async throws -> Download {
        guard validAddress(url) else { throw UTMFlClashError.invalidSubscription }
        configuration.timeoutIntervalForResource = 45
        configuration.timeoutIntervalForRequest = 20
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: SubscriptionRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Clash.Meta UTM-FlClash", forHTTPHeaderField: "User-Agent")
        let limit = 16 * 1024 * 1024
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw UTMFlClashError.download
            }
            guard http.expectedContentLength <= limit else { throw UTMFlClashError.tooLarge }
            var content = Data()
            for try await byte in bytes {
                guard content.count < limit else { throw UTMFlClashError.tooLarge }
                content.append(byte)
            }
            guard !content.isEmpty else { throw UTMFlClashError.download }
            return Download(content: content, usage: Usage(http.value(forHTTPHeaderField: "Subscription-Userinfo")))
        } catch let error as UTMFlClashError {
            throw error
        } catch {
            // URLSession's error description can contain the complete subscription URL.
            throw UTMFlClashError.download
        }
    }
}

private final class SubscriptionRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, UTMFlClashSubscription.validAddress(url),
              response.url?.scheme != "https" || url.scheme == "https" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

@MainActor
final class UTMFlClashProfiles: ObservableObject {
    typealias Subscription = UTMFlClashSubscription
    let vmID: UUID
    private(set) weak var vm: (any UTMFlClashMachine)?
    private let fetch: (URL) async throws -> Subscription.Download
    private var monitor: Task<Void, Never>?
    private var retryAfter = Date.distantPast
    private var revision: UTMFlClashNetwork.FileRevision?
    @Published private(set) var localOnly: Bool
    @Published private(set) var items: [Subscription] = []
    @Published private(set) var working = false
    @Published private(set) var failure: UTMFlClashError?
    var error: String? { failure?.localizedDescription }
    @Published private(set) var lastApplied: Date?
    @Published private(set) var activeSubnet: UTMFlClashSubnet?

    init(vmID: UUID, vm: (any UTMFlClashMachine)? = nil, fetch: ((URL) async throws -> Data)? = nil) {
        self.vmID = vmID
        self.localOnly = Self.localOnly(for: vmID)
        self.vm = vm
        if let fetch = fetch {
            self.fetch = { url in Subscription.Download(content: try await fetch(url), usage: nil) }
        } else {
            self.fetch = { try await Subscription.download($0) }
        }
    }

    // Permission belongs to this host and VM. Never import it from a profile,
    // VM bundle or backup, including backups made before this preference existed.
    private nonisolated static func permissionKey(_ id: UUID) -> String {
        "FlClashAllowRemoteSources." + id.uuidString
    }

    nonisolated static func localOnly(for id: UUID?) -> Bool {
        guard let id else { return true }
        return !UserDefaults.standard.bool(forKey: permissionKey(id))
    }

    nonisolated static func resetLocalOnly(for id: UUID) {
        UserDefaults.standard.removeObject(forKey: permissionKey(id))
    }

    func setLocalOnly(_ enabled: Bool) async throws {
        guard enabled != Self.localOnly(for: vmID) else {
            localOnly = enabled
            return
        }
        if let vm {
            guard let url = activeURL else { throw UTMFlClashError.unavailable }
            let data = try await UTMFlClashNetwork.background {
                try UTMFlClashNetwork.readProfile(url, allowRemote: !enabled)
            }
            // Apply first. A rejected active profile must never leave the UI
            // claiming protection while a remote worker is still running.
            try await vm.applyFlClashProfile(url, data: data, localOnly: enabled)
        }
        if enabled {
            UserDefaults.standard.removeObject(forKey: Self.permissionKey(vmID))
        } else {
            UserDefaults.standard.set(true, forKey: Self.permissionKey(vmID))
        }
        localOnly = enabled
    }

    deinit { monitor?.cancel() }

    var activeURL: URL? { vm?.currentFlClashProfile }

    func file(_ item: Subscription) -> URL { Subscription.file(item.id, for: vmID) }

    func load() async {
        localOnly = Self.localOnly(for: vmID)
        let id = vmID
        do {
            let loaded = try await UTMFlClashNetwork.background { try Subscription.list(for: id) }
            if !working { items = loaded }
        } catch {
            failure = .storage
        }
    }

    @discardableResult
    func perform(_ operation: () async throws -> Void) async -> Bool {
        guard !working else { return false }
        working = true
        failure = nil
        defer { working = false }
        do {
            try await operation()
            return true
        } catch {
            failure = error as? UTMFlClashError ?? .storage
            return false
        }
    }

    /// Active subscriptions replace the cached profile only after this engine accepts the change.
    func update(_ item: Subscription) async throws {
        guard !Self.localOnly(for: vmID) else { throw UTMFlClashError.localOnly }
        guard !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = item.address, Subscription.validAddress(url) else { throw UTMFlClashError.invalidSubscription }
        let response = try await fetch(url)
        var received = item
        received.usage = response.usage
        try await save(received, data: response.content)
    }

    func updateAll() async throws {
        guard !Self.localOnly(for: vmID) else { throw UTMFlClashError.localOnly }
        var firstFailure: Error?
        for item in items where item.address != nil {
            try Task.checkCancellation()
            do { try await update(item) } catch { firstFailure = firstFailure ?? error }
        }
        if let failure = firstFailure { throw failure }
    }

    func save(_ item: Subscription, data: Data) async throws {
        guard data.count <= 16 * 1024 * 1024 else { throw UTMFlClashError.tooLarge }
        guard !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw UTMFlClashError.invalidProfile }
        let restricted = Self.localOnly(for: vmID)
        guard !restricted || item.address == nil else { throw UTMFlClashError.localOnly }
        let content = try await UTMFlClashNetwork.normalizeSubscription(data, localOnly: restricted)
        var updated = item
        updated.updated = Date()
        let saved = updated
        let id = vmID
        let target = file(item)
        let temporary = try await UTMFlClashNetwork.background { try saved.stage(content: content, for: id) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        guard Self.localOnly(for: vmID) == restricted else { throw UTMFlClashError.busy }
        if let vm = vm, vm.currentFlClashProfile == target {
            try await vm.applyFlClashProfile(target, data: content, staged: temporary, isSubscription: item.address != nil)
            lastApplied = Date()
        } else {
            try Subscription.publish(temporary, to: target)
        }
        items.removeAll { $0.id == item.id }
        items.append(saved)
        items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        retryAfter = .distantPast
    }

    func remove(_ item: Subscription, active: URL?) throws {
        let url = file(item)
        guard url != active, url != activeURL,
              UTMRegistry.shared.entry(for: vmID.uuidString)?.flClashSubscriptionID != item.id else {
            throw UTMFlClashError.inUse
        }
        try FileManager.default.removeItem(at: url)
        items.removeAll { $0.id == item.id }
    }

    func apply(_ url: URL, reset: Bool = false) async throws {
        guard let vm = vm else { throw UTMFlClashError.unavailable }
        let allowRemote = !Self.localOnly(for: vmID)
        let (stamp, data) = try await UTMFlClashNetwork.background {
            (UTMFlClashNetwork.fileRevision(url), try UTMFlClashNetwork.readProfile(url, allowRemote: allowRemote))
        }
        try await vm.applyFlClashProfile(url, data: data, reset: reset)
        revision = stamp
        lastApplied = Date()
        retryAfter = .distantPast
    }

    func prepareSession(_ network: UTMFlClashNetwork) {
        activeSubnet = network.subnet
        revision = network.initialRevision
        retryAfter = .distantPast
        lastApplied = Date()
        failure = nil
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            await self?.load()
            while !Task.isCancelled {
                await self?.checkForUpdates()
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            }
        }
    }

    func stopMonitoring() {
        monitor?.cancel()
        monitor = nil
    }

    func checkForUpdates(now: Date = Date()) async {
        guard !working, let vm = vm, vm.state == .started, let url = vm.currentFlClashProfile else { return }
        if Subscription.isManaged(url) {
            guard !Self.localOnly(for: vmID), now >= retryAfter, let item = items.first(where: { file($0) == url }), item.isDue(at: now) else { return }
            if !(await perform({ try await self.update(item) })) {
                retryAfter = now.addingTimeInterval(300)
            }
        } else {
            let stamp = try? await UTMFlClashNetwork.background { UTMFlClashNetwork.fileRevision(url) }
            guard !Task.isCancelled, !working, vm.currentFlClashProfile == url, revision != stamp else { return }
            // Do not resubmit the same malformed file every tick. A new write or manual
            // reload retries it. A concurrent node switch should only defer the attempt.
            let previous = revision
            revision = stamp
            let success = await perform { try await self.apply(url) }
            if !success && failure == .busy { revision = previous }
        }
    }
}

extension UTMFlClashProfiles {
    func restore(_ backup: UTMFlClashBackup) async throws -> URL? {
        let imported = try await backup.restore(vmID: vmID)
        defer { try? FileManager.default.removeItem(at: imported.staged) }
        do {
            try Task.checkCancellation()
            if let vm = vm {
                guard let url = imported.active else { throw UTMFlClashError.missingProfile }
                let allowRemote = !Self.localOnly(for: vmID)
                let data = try await UTMFlClashNetwork.background { try UTMFlClashNetwork.readProfile(url, allowRemote: allowRemote) }
                try await vm.applyFlClashProfile(url, data: data, staged: imported.staged, overrides: backup.overrides,
                                                  restoredPicks: backup.selections)
            } else {
                try Subscription.publish(imported.staged, to: UTMFlClashOverrides.file(vmID))
            }
        } catch {
            for item in imported.items { try? FileManager.default.removeItem(at: file(item)) }
            throw error
        }
        items += imported.items
        items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return imported.active
    }
}
