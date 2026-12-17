// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import CommonCrypto
import CryptoKit

/// Portable VM settings. No bookmarks, host paths, telemetry or WebDAV credentials.
struct UTMFlClashBackup: Codable, Sendable {
    typealias Profile = UTMFlClashSubscription
    let profiles: [Profile.Document]
    let active: UUID?
    let selections: [String: String]
    let overrides: UTMFlClashOverrides
    static let limit = 64 * 1024 * 1024
    private static let magic = Data("UTMFC01".utf8)

    static func snapshot(vmID: UUID, url: URL?, picks: [String: String]) throws -> Self {
        let restricted = UTMFlClashProfiles.localOnly(for: vmID)
        var docs = try Profile.list(for: vmID)
            .filter { !restricted || $0.address == nil }
            .map { try Profile.read(Profile.file($0.id, for: vmID)) }
        var selected = Profile.identifier(url, for: vmID)
        if let url = url, selected == nil {
            let local = Profile(name: url.lastPathComponent, address: nil, intervalHours: 0, updated: Date())
            let data = try UTMFlClashNetwork.readProfile(url)
            docs.append(.init(subscription: local, content: data))
            selected = local.id
        }
        guard !docs.isEmpty, selected == nil || docs.contains(where: { $0.subscription.id == selected }) else {
            throw UTMFlClashError.missingProfile
        }
        return Self(profiles: docs, active: selected, selections: picks, overrides: try .read(vmID))
    }

    private static func key(password: String, salt: Data) throws -> SymmetricKey {
        guard !password.isEmpty else { throw UTMFlClashError.backup }
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = salt.withUnsafeBytes { buffer in
            password.withCString { pass in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass, password.utf8.count,
                                      buffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &bytes, 32)
            }
        }
        guard result == kCCSuccess else { throw UTMFlClashError.backup }
        return SymmetricKey(data: bytes)
    }

    func seal(password: String) throws -> Data {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try Self.key(password: password, salt: salt)
        let data = try PropertyListEncoder().encode(self)
        guard data.count <= Self.limit - 64,
              let sealed = try AES.GCM.seal(data, using: key, authenticating: Self.magic).combined else {
            throw UTMFlClashError.backup
        }
        return Self.magic + salt + sealed
    }

    static func open(_ data: Data, password: String) throws -> Self {
        do {
            guard data.count <= limit, data.count > magic.count + 44, data.starts(with: magic) else { throw UTMFlClashError.backup }
            let payload = data.dropFirst(magic.count)
            let key = try key(password: password, salt: Data(payload.prefix(16)))
            let box = try AES.GCM.SealedBox(combined: payload.dropFirst(16))
            let decoded = try AES.GCM.open(box, using: key, authenticating: magic)
            let backup = try PropertyListDecoder().decode(Self.self, from: decoded)
            let ids = Set(backup.profiles.map { $0.subscription.id })
            guard ids.count == backup.profiles.count, !ids.isEmpty, backup.active.map(ids.contains) ?? true,
                  backup.profiles.allSatisfy({ doc in
                      !doc.subscription.name.isEmpty && doc.content.count <= 16 * 1024 * 1024 &&
                      doc.subscription.address.map(Profile.validAddress) ?? true
                  }) else { throw UTMFlClashError.backup }
            return backup
        } catch { throw UTMFlClashError.backup }
    }

    /// Validate every document before importing any. Imported profiles get new IDs,
    /// so failed restores can remove their copies without touching existing entries.
    func restore(vmID: UUID) async throws -> (items: [Profile], active: URL?, staged: URL) {
        let restricted = UTMFlClashProfiles.localOnly(for: vmID)
        guard !restricted || profiles.allSatisfy({ $0.subscription.address == nil }) else { throw UTMFlClashError.localOnly }
        var docs: [Profile.Document] = []
        var selected: URL?
        for doc in profiles {
            try Task.checkCancellation()
            let data = try await UTMFlClashNetwork.normalizeSubscription(doc.content, localOnly: restricted)
            var copy = doc.subscription
            copy.id = UUID()
            if doc.subscription.id == active {
                try await UTMFlClashNetwork.background {
                    let result = try overrides.compose(data)
                    if restricted { try UTMFlClashNetwork.checkLocal(Data(result.text.utf8)) }
                }
                selected = Profile.file(copy.id, for: vmID)
            }
            docs.append(.init(subscription: copy, content: data))
        }
        let staged = try overrides.stage(for: vmID)
        do {
            for doc in docs {
                let path = try doc.subscription.stage(content: doc.content, for: vmID)
                defer { try? FileManager.default.removeItem(at: path) }
                try Profile.publish(path, to: Profile.file(doc.subscription.id, for: vmID))
            }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            for doc in docs { try? FileManager.default.removeItem(at: Profile.file(doc.subscription.id, for: vmID)) }
            throw error
        }
        return (docs.map(\.subscription), selected, staged)
    }
}

final class UTMFlClashWebDAV: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func request(url: URL, user: String, password: String, upload: Data?) throws -> URLRequest {
        guard UTMFlClashSubscription.validAddress(url), url.scheme?.lowercased() == "https",
              url.fragment == nil, !user.contains(":") else { throw UTMFlClashError.webDAV }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = upload == nil ? "GET" : "PUT"
        if !user.isEmpty {
            request.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        if let upload = upload {
            request.httpBody = upload
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    func transfer(url: URL, user: String, password: String, upload: Data?,
                  configuration config: URLSessionConfiguration = .ephemeral) async throws -> Data {
        let request = try Self.request(url: url, user: user, password: password, upload: upload)
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.expectedContentLength <= UTMFlClashBackup.limit else { throw UTMFlClashError.webDAV }
            guard upload == nil else { return Data() }
            var result = Data()
            for try await byte in bytes {
                guard result.count < UTMFlClashBackup.limit else { throw UTMFlClashError.webDAV }
                result.append(byte)
            }
            return result
        } catch { throw UTMFlClashError.webDAV }
    }
}
