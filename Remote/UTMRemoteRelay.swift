//
// Copyright © 2026 UTM contributors. All rights reserved.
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

// Relay mode: UTM (the host) and UTM Remote (the client) both connect out to a relay server, which
// pairs a client with the host it asks for and copies bytes between them. UTM accepts relayed
// sessions directly into its remote server; nothing is forwarded to a port on the Mac.
//
// Both ends dial out, so neither can take the TLS server role, and the relay must not be able to
// read or change a session. Each session therefore runs its own handshake inside the relayed
// stream: an X25519 key exchange whose transcript both sides sign with their existing UTM Remote
// identities, then ChaCha20-Poly1305 records with a key and counter nonce per direction. The
// client pins the host's certificate fingerprint, which is also how it names the host to the
// relay; the host learns the client's fingerprint and approves it like any other connection.
//
// The framer delivers whole messages, so SwiftConnect's Connection and Peer run on top unchanged.

import Foundation
import Network
import CryptoKit
import Security

enum UTMRemoteRelay {
    static let defaultPort: UInt16 = 7000
    static let handshakeTimeout: TimeInterval = 20

    fileprivate static let magicHost = Data("UTMRHOS1".utf8)
    fileprivate static let magicAccept = Data("UTMRACC1".utf8)
    fileprivate static let magicClient = Data("UTMRCLI1".utf8)
    fileprivate static let magicSession = Data("UTME2E01".utf8)
    fileprivate static let transcriptLabel = Data("UTM Remote relay v1".utf8)
    fileprivate static let keysLabel = Data("UTM Remote relay v1 keys".utf8)
    fileprivate static let hostSignatureLabel = Data("UTM Remote relay v1 host signature".utf8)
    fileprivate static let clientSignatureLabel = Data("UTM Remote relay v1 client signature".utf8)

    fileprivate static let nonceSize = 32
    fileprivate static let fingerprintSize = 32
    fileprivate static let sessionIDSize = 16
    fileprivate static let proofSize = 32
    fileprivate static let tagSize = 16
    fileprivate static let maxRecordPayload = 64 * 1024
    fileprivate static let maxHandshakeMessage = 16 * 1024
    fileprivate static let maxMessageSize = 256 * 1024 * 1024
    fileprivate static let finalRecordFlag: UInt8 = 1

    /// HMAC-SHA256 over length-prefixed parts, matching the relay server.
    fileprivate static func mac(_ key: Data, _ parts: Data...) -> Data {
        var message = Data()
        for part in parts {
            message.append(bigEndian: UInt32(part.count))
            message.append(part)
        }
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    fileprivate static func randomData(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(status == errSecSuccess, "cannot generate random bytes")
        return data
    }

    fileprivate static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else {
            return false
        }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) {
            difference |= x ^ y
        }
        return difference == 0
    }

    fileprivate static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 4
        tcp.connectionTimeout = 15
        return NWParameters(tls: nil, tcp: tcp)
    }
}

// MARK: - Address and pairing

struct UTMRemoteRelayAddress: Hashable {
    let host: String
    let port: UInt16

    /// Parses `host`, `host:port`, `[ipv6]` or `[ipv6]:port`.
    init?(_ string: String) {
        let text = string.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            return nil
        }
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else {
                return nil
            }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if rest.isEmpty {
                port = UTMRemoteRelay.defaultPort
            } else if rest.hasPrefix(":"), let value = UInt16(rest.dropFirst()), value > 0 {
                port = value
            } else {
                return nil
            }
        } else if let colon = text.lastIndex(of: ":"), text.firstIndex(of: ":") == colon {
            guard let value = UInt16(text[text.index(after: colon)...]), value > 0 else {
                return nil
            }
            host = String(text[..<colon])
            port = value
        } else {
            host = text
            port = UTMRemoteRelay.defaultPort
        }
        guard !host.isEmpty else {
            return nil
        }
    }

    var description: String {
        let printedHost = host.contains(":") ? "[\(host)]" : host
        return port == UTMRemoteRelay.defaultPort ? printedHost : "\(printedHost):\(port)"
    }

    var endpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
    }
}

/// Everything a client needs to reach a host through a relay, shared as a `utm-relay:` link.
struct UTMRemoteRelayPairing {
    static let scheme = "utm-relay"

    var address: UTMRemoteRelayAddress
    var token: String
    var fingerprint: [UInt8]
    var name: String?

    init(address: UTMRemoteRelayAddress, token: String, fingerprint: [UInt8], name: String?) {
        self.address = address
        self.token = token
        self.fingerprint = fingerprint
        self.name = name
    }

    init?(link: String) {
        guard let components = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == Self.scheme,
              let host = components.host, !host.isEmpty else {
            return nil
        }
        let items = Dictionary(components.queryItems?.map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { a, _ in a })
        let bareHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let hostText = bareHost.contains(":") ? "[\(bareHost)]" : bareHost
        guard let address = UTMRemoteRelayAddress(components.port.map { "\(hostText):\($0)" } ?? hostText),
              let token = items["token"], !token.isEmpty,
              let hex = items["fingerprint"], let fingerprint = [UInt8](relayHexString: hex),
              fingerprint.count == UTMRemoteRelay.fingerprintSize else {
            return nil
        }
        self.address = address
        self.token = token
        self.fingerprint = fingerprint
        self.name = items["name"].flatMap { $0.isEmpty ? nil : $0 }
    }

    var link: String {
        var components = URLComponents()
        components.scheme = Self.scheme
        if address.host.contains(":") {
            components.percentEncodedHost = "[\(address.host)]"
        } else {
            components.host = address.host
        }
        components.port = Int(address.port)
        var items = [URLQueryItem(name: "token", value: token),
                     URLQueryItem(name: "fingerprint", value: fingerprint.map { String(format: "%02x", $0) }.joined())]
        if let name = name, !name.isEmpty {
            items.append(URLQueryItem(name: "name", value: name))
        }
        components.queryItems = items
        // a link must not leave "+" in the token for a parser to read as a space
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.string ?? ""
    }
}

private extension Array where Element == UInt8 {
    init?(relayHexString: String) {
        let clean = relayHexString.replacingOccurrences(of: ":", with: "")
        guard clean.count % 2 == 0 else {
            return nil
        }
        var bytes = [UInt8]()
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index = next
        }
        self = bytes
    }
}

// MARK: - Errors

enum UTMRemoteRelayError: Error, Equatable {
    case invalidAddress(String)
    case relayAuthenticationFailed
    case hostOffline(String)
    case refused(String)
    case busy(String)
    case hostIdentityMismatch
    case peerAuthenticationFailed
    case protocolError(String)
    case timedOut
    case unsupportedKey
    case unsupportedSystem
    case qemuDisplayUnavailable
}

extension UTMRemoteRelayError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .invalidAddress(let address):
            return String.localizedStringWithFormat(NSLocalizedString("The relay address “%@” is not valid.", comment: "UTMRemoteRelay"), address)
        case .relayAuthenticationFailed:
            return NSLocalizedString("The relay rejected the token, or this is not a UTM relay. Check the relay address and token.", comment: "UTMRemoteRelay")
        case .hostOffline:
            return NSLocalizedString("The Mac is not connected to the relay. Make sure UTM Server is running with relay mode on.", comment: "UTMRemoteRelay")
        case .refused(let message):
            return String.localizedStringWithFormat(NSLocalizedString("The relay could not open a session with the Mac: %@", comment: "UTMRemoteRelay"), message)
        case .busy:
            return NSLocalizedString("The relay has too many sessions open. Try again later.", comment: "UTMRemoteRelay")
        case .hostIdentityMismatch:
            return NSLocalizedString("The Mac answering through the relay does not have the expected fingerprint.", comment: "UTMRemoteRelay")
        case .peerAuthenticationFailed:
            return NSLocalizedString("The other side of the relayed session could not be authenticated.", comment: "UTMRemoteRelay")
        case .protocolError(let message):
            return String.localizedStringWithFormat(NSLocalizedString("Relay protocol error: %@", comment: "UTMRemoteRelay"), message)
        case .timedOut:
            return NSLocalizedString("Timed out setting up the relayed session.", comment: "UTMRemoteRelay")
        case .unsupportedKey:
            return NSLocalizedString("The UTM Remote key cannot be used for relay mode.", comment: "UTMRemoteRelay")
        case .unsupportedSystem:
            return NSLocalizedString("Relay mode requires macOS 12.3 or iOS 15.4 or later.", comment: "UTMRemoteRelay")
        case .qemuDisplayUnavailable:
            return NSLocalizedString("QEMU virtual machines cannot be displayed through a relay yet. Connect on the same network as the Mac to start this virtual machine.", comment: "UTMRemoteRelay")
        }
    }
}

// MARK: - Identity

/// A UTM Remote identity in the form the session handshake uses.
struct UTMRemoteRelayIdentity {
    let certificate: Data
    let fingerprint: [UInt8]
    fileprivate let privateKey: SecKey
    fileprivate let algorithm: SecKeyAlgorithm

    init(_ identity: SecIdentity) throws {
        var certificate: SecCertificate?
        var privateKey: SecKey?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate = certificate,
              SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess, let privateKey = privateKey,
              let algorithm = Self.algorithm(for: privateKey) else {
            throw UTMRemoteRelayError.unsupportedKey
        }
        self.certificate = SecCertificateCopyData(certificate) as Data
        self.fingerprint = Array(SHA256.hash(data: self.certificate))
        self.privateKey = privateKey
        self.algorithm = algorithm
    }

    fileprivate static func algorithm(for key: SecKey) -> SecKeyAlgorithm? {
        guard let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              let type = attributes[kSecAttrKeyType] as? String else {
            return nil
        }
        if type == (kSecAttrKeyTypeRSA as String) {
            return .rsaSignatureMessagePSSSHA256
        } else if type == (kSecAttrKeyTypeECSECPrimeRandom as String) {
            return .ecdsaSignatureMessageX962SHA256
        } else {
            return nil
        }
    }

    fileprivate func sign(_ data: Data) -> Data? {
        SecKeyCreateSignature(privateKey, algorithm, data as CFData, nil) as Data?
    }

    /// Returns the fingerprint of `certificate` if `signature` over `data` was made with its key.
    fileprivate static func verify(certificate: Data, signature: Data, data: Data) -> [UInt8]? {
        guard let parsed = SecCertificateCreateWithData(nil, certificate as CFData),
              let key = SecCertificateCopyKey(parsed),
              let algorithm = algorithm(for: key),
              SecKeyVerifySignature(key, algorithm, data as CFData, signature as CFData, nil) else {
            return nil
        }
        return Array(SHA256.hash(data: certificate))
    }
}

// MARK: - Session

/// Settings and results of one relayed session, carried to the framer in its options.
final class UTMRemoteRelaySession {
    fileprivate static let optionsKey = "UTMRemoteRelaySession"

    enum Role {
        /// UTM Remote, asking the relay for the host with this certificate fingerprint
        case client(hostFingerprint: [UInt8], token: Data)
        /// UTM, taking a session the relay offered on its control connection
        case host(sessionID: Data, acceptProof: Data)
    }

    let role: Role
    let identity: UTMRemoteRelayIdentity

    private let lock = NSLock()
    private var _peerFingerprint: [UInt8]?
    private var _failure: UTMRemoteRelayError?
    private weak var connection: NWConnection?

    init(role: Role, identity: UTMRemoteRelayIdentity) {
        self.role = role
        self.identity = identity
    }

    /// The other side's certificate fingerprint, once the handshake has verified it.
    var peerFingerprint: [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        return _peerFingerprint
    }

    /// Why the session failed, when the relay or the handshake said so.
    var failure: UTMRemoteRelayError? {
        lock.lock()
        defer { lock.unlock() }
        return _failure
    }

    fileprivate func setPeerFingerprint(_ fingerprint: [UInt8]) {
        lock.lock()
        _peerFingerprint = fingerprint
        lock.unlock()
    }

    fileprivate func setFailure(_ error: UTMRemoteRelayError) {
        lock.lock()
        if _failure == nil {
            _failure = error
        }
        lock.unlock()
    }

    /// A protocol that fails before the connection is ready leaves the connection waiting to retry,
    /// not failed, and SwiftConnect keeps waiting with it; cancelling hands the failure to the caller.
    fileprivate func cancelConnection() {
        lock.lock()
        let connection = connection
        lock.unlock()
        connection?.cancel()
    }

    /// A connection that runs this session; SwiftConnect's `Connection(connection:)` starts it.
    @available(macOS 12.3, iOS 15.4, *)
    func makeConnection(to address: UTMRemoteRelayAddress) -> NWConnection {
        let parameters = UTMRemoteRelay.tcpParameters()
        let framer = NWProtocolFramer.Options(definition: UTMRemoteRelayProtocol.definition)
        framer[Self.optionsKey] = self
        parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
        let connection = NWConnection(to: address.endpoint, using: parameters)
        lock.lock()
        self.connection = connection
        lock.unlock()
        return connection
    }

    /// The relay session a connection runs, if it is one.
    static func session(of connection: NWConnection) -> UTMRemoteRelaySession? {
        guard #available(macOS 12.3, iOS 15.4, *) else {
            return nil
        }
        for options in connection.parameters.defaultProtocolStack.applicationProtocols {
            if let framer = options as? NWProtocolFramer.Options, let session = framer[optionsKey] as? UTMRemoteRelaySession {
                return session
            }
        }
        return nil
    }
}

// MARK: - Framer

@available(macOS 12.3, iOS 15.4, *)
final class UTMRemoteRelayProtocol: NWProtocolFramerImplementation {
    static let definition = NWProtocolFramer.Definition(implementation: UTMRemoteRelayProtocol.self)
    static let label = "UTM Remote Relay"

    private enum Stage {
        case relayProof
        case relayStatus
        case clientHello
        case hostHello
        case clientIdentity
        case ready
        case failed
    }

    private struct Keys {
        let hostHandshake: SymmetricKey
        let clientHandshake: SymmetricKey
        let clientToHost: SymmetricKey
        let hostToClient: SymmetricKey
    }

    private var stage: Stage = .failed
    private var session: UTMRemoteRelaySession!
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private var relayClientNonce = Data()
    private var localNonce = Data()
    private var transcript = Data()
    private var keys: Keys?
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0
    private var inbound = Data()
    private var isSendingMessage = false
    /// How many bytes the last read was waiting for: Network.framework buffers that many before calling again.
    private var bytesNeeded = 0

    required init(framer: NWProtocolFramer.Instance) {
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        guard let session = framer.options[UTMRemoteRelaySession.optionsKey] as? UTMRemoteRelaySession else {
            framer.markFailed(error: .posix(.EINVAL))
            return .willMarkReady
        }
        self.session = session
        framer.scheduleWakeup(wakeupTime: .milliseconds(UInt64(UTMRemoteRelay.handshakeTimeout * 1000)))
        switch session.role {
        case .client(let hostFingerprint, _):
            relayClientNonce = UTMRemoteRelay.randomData(UTMRemoteRelay.nonceSize)
            framer.writeOutput(data: UTMRemoteRelay.magicClient + Data(hostFingerprint) + relayClientNonce)
            stage = .relayProof
        case .host(let sessionID, let acceptProof):
            framer.writeOutput(data: UTMRemoteRelay.magicAccept + sessionID + acceptProof)
            stage = .clientHello
        }
        return .willMarkReady
    }

    func wakeup(framer: NWProtocolFramer.Instance) {
        if stage != .ready && stage != .failed {
            fail(framer, .timedOut)
        }
    }

    func stop(framer: NWProtocolFramer.Instance) -> Bool {
        true
    }

    func cleanup(framer: NWProtocolFramer.Instance) {
    }

    // MARK: Input

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            bytesNeeded = 0
            let progressed: Bool
            switch stage {
            case .relayProof:
                progressed = readRelayProof(framer)
            case .relayStatus:
                progressed = readRelayStatus(framer)
            case .clientHello:
                progressed = readClientHello(framer)
            case .hostHello:
                progressed = readHostHello(framer)
            case .clientIdentity:
                progressed = readClientIdentity(framer)
            case .ready:
                progressed = readRecord(framer)
            case .failed:
                return 0
            }
            if !progressed {
                return stage == .failed ? 0 : bytesNeeded
            }
        }
    }

    /// Reads a fixed-size item, or nothing if it has not fully arrived.
    private func read(_ framer: NWProtocolFramer.Instance, count: Int) -> Data? {
        var result: Data?
        _ = framer.parseInput(minimumIncompleteLength: count, maximumLength: count) { buffer, _ in
            guard let buffer = buffer, buffer.count >= count else {
                return 0
            }
            result = Data(buffer.prefix(count))
            return count
        }
        if result == nil {
            bytesNeeded = count
        }
        return result
    }

    /// Reads a header and the body whose size the header gives, or nothing until both have arrived.
    ///
    /// The header is only peeked at first, so the second parse can ask for the whole item: a framer
    /// asked for less does not keep buffering, and a large record would never arrive in full.
    private func read(_ framer: NWProtocolFramer.Instance, headerSize: Int, maxBodySize: Int, bodySize: (Data) -> Int) -> (header: Data, body: Data)? {
        var size: Int?
        _ = framer.parseInput(minimumIncompleteLength: headerSize, maximumLength: headerSize) { buffer, _ in
            guard let buffer = buffer, buffer.count >= headerSize else {
                return 0
            }
            size = bodySize(Data(buffer.prefix(headerSize)))
            return 0
        }
        guard let size = size else {
            bytesNeeded = headerSize
            return nil
        }
        guard size >= 0 && size <= maxBodySize else {
            fail(framer, .protocolError("oversized message"))
            return nil
        }
        let total = headerSize + size
        var result: (Data, Data)?
        _ = framer.parseInput(minimumIncompleteLength: total, maximumLength: total) { buffer, _ in
            guard let buffer = buffer, buffer.count >= total else {
                return 0
            }
            result = (Data(buffer.prefix(headerSize)), Data(buffer[headerSize..<total]))
            return total
        }
        if result == nil {
            bytesNeeded = total
        }
        return result
    }

    private func readRelayProof(_ framer: NWProtocolFramer.Instance) -> Bool {
        guard case .client(let hostFingerprint, let token) = session.role else {
            return false
        }
        guard let data = read(framer, count: UTMRemoteRelay.nonceSize + UTMRemoteRelay.proofSize) else {
            return false
        }
        let relayNonce = data.prefix(UTMRemoteRelay.nonceSize)
        let proof = data.suffix(UTMRemoteRelay.proofSize)
        let host = Data(hostFingerprint)
        guard UTMRemoteRelay.constantTimeEqual(proof, UTMRemoteRelay.mac(token, Data("relay-client".utf8), host, relayClientNonce, relayNonce)) else {
            fail(framer, .relayAuthenticationFailed)
            return false
        }
        framer.writeOutput(data: UTMRemoteRelay.mac(token, Data("client".utf8), host, relayClientNonce, relayNonce))
        stage = .relayStatus
        return true
    }

    private func readRelayStatus(_ framer: NWProtocolFramer.Instance) -> Bool {
        guard let (header, body) = read(framer, headerSize: 2, maxBodySize: 255, bodySize: { Int($0[$0.startIndex + 1]) }) else {
            return false
        }
        let message = String(decoding: body, as: UTF8.self)
        switch header[header.startIndex] {
        case 0:
            localNonce = UTMRemoteRelay.randomData(UTMRemoteRelay.nonceSize)
            framer.writeOutput(data: UTMRemoteRelay.magicSession + ephemeral.publicKey.rawRepresentation + localNonce)
            stage = .hostHello
            return true
        case 1:
            fail(framer, .hostOffline(message))
        case 2:
            fail(framer, .refused(message))
        case 3:
            fail(framer, .busy(message))
        default:
            fail(framer, .protocolError("unknown relay status"))
        }
        return false
    }

    /// Host: the client's key share. Answers with ours and our signed, encrypted identity.
    private func readClientHello(_ framer: NWProtocolFramer.Instance) -> Bool {
        let magicSize = UTMRemoteRelay.magicSession.count
        guard let data = read(framer, count: magicSize + 32 + UTMRemoteRelay.nonceSize) else {
            return false
        }
        guard data.prefix(magicSize) == UTMRemoteRelay.magicSession else {
            fail(framer, .protocolError("the client is not UTM Remote"))
            return false
        }
        let clientShare = Data(data[magicSize..<(magicSize + 32)])
        let clientNonce = Data(data.suffix(UTMRemoteRelay.nonceSize))
        localNonce = UTMRemoteRelay.randomData(UTMRemoteRelay.nonceSize)
        let hostShare = ephemeral.publicKey.rawRepresentation
        guard deriveKeys(framer, clientShare: clientShare, clientNonce: clientNonce, hostShare: hostShare, hostNonce: localNonce, peerShare: clientShare),
              let keys = keys,
              let sealed = sealIdentity(framer, signing: UTMRemoteRelay.hostSignatureLabel + transcript, key: keys.hostHandshake) else {
            return false
        }
        var reply = hostShare + localNonce
        reply.append(bigEndian: UInt32(sealed.count))
        reply.append(sealed)
        framer.writeOutput(data: reply)
        stage = .clientIdentity
        return true
    }

    /// Client: the host's key share and identity. Checks it is the host we asked for, then sends ours.
    private func readHostHello(_ framer: NWProtocolFramer.Instance) -> Bool {
        guard case .client(let hostFingerprint, _) = session.role else {
            return false
        }
        let headerSize = 32 + UTMRemoteRelay.nonceSize + 4
        guard let (header, sealed) = read(framer, headerSize: headerSize, maxBodySize: UTMRemoteRelay.maxHandshakeMessage, bodySize: { Int($0.bigEndianUInt32(at: headerSize - 4)) }) else {
            return false
        }
        let hostShare = Data(header.prefix(32))
        let hostNonce = Data(header[(header.startIndex + 32)..<(header.startIndex + 32 + UTMRemoteRelay.nonceSize)])
        guard deriveKeys(framer, clientShare: ephemeral.publicKey.rawRepresentation, clientNonce: localNonce, hostShare: hostShare, hostNonce: hostNonce, peerShare: hostShare),
              let keys = keys,
              let fingerprint = openIdentity(framer, sealed: sealed, signed: UTMRemoteRelay.hostSignatureLabel + transcript, key: keys.hostHandshake) else {
            return false
        }
        guard fingerprint == hostFingerprint else {
            fail(framer, .hostIdentityMismatch)
            return false
        }
        guard let ours = sealIdentity(framer, signing: UTMRemoteRelay.clientSignatureLabel + transcript + Data(fingerprint), key: keys.clientHandshake) else {
            return false
        }
        var reply = Data()
        reply.append(bigEndian: UInt32(ours.count))
        reply.append(ours)
        framer.writeOutput(data: reply)
        session.setPeerFingerprint(fingerprint)
        sendKey = keys.clientToHost
        receiveKey = keys.hostToClient
        becomeReady(framer)
        return true
    }

    /// Host: the client's identity. The server decides later whether this fingerprint is allowed.
    private func readClientIdentity(_ framer: NWProtocolFramer.Instance) -> Bool {
        guard let (_, sealed) = read(framer, headerSize: 4, maxBodySize: UTMRemoteRelay.maxHandshakeMessage, bodySize: { Int($0.bigEndianUInt32(at: 0)) }),
              let keys = keys else {
            return false
        }
        guard let fingerprint = openIdentity(framer, sealed: sealed, signed: UTMRemoteRelay.clientSignatureLabel + transcript + Data(session.identity.fingerprint), key: keys.clientHandshake) else {
            return false
        }
        session.setPeerFingerprint(fingerprint)
        sendKey = keys.hostToClient
        receiveKey = keys.clientToHost
        becomeReady(framer)
        return true
    }

    private func becomeReady(_ framer: NWProtocolFramer.Instance) {
        stage = .ready
        framer.scheduleWakeup(wakeupTime: .forever)
        framer.markReady()
    }

    private func readRecord(_ framer: NWProtocolFramer.Instance) -> Bool {
        guard let key = receiveKey,
              let (header, sealed) = read(framer, headerSize: 5, maxBodySize: UTMRemoteRelay.maxRecordPayload + UTMRemoteRelay.tagSize, bodySize: { Int($0.bigEndianUInt32(at: 0)) }) else {
            return false
        }
        let flags = header[header.startIndex + 4]
        guard flags & ~UTMRemoteRelay.finalRecordFlag == 0, sealed.count >= UTMRemoteRelay.tagSize else {
            fail(framer, .protocolError("malformed record"))
            return false
        }
        guard let plaintext = open(sealed, key: key, counter: receiveCounter, header: header) else {
            fail(framer, .peerAuthenticationFailed)
            return false
        }
        receiveCounter += 1
        guard inbound.count + plaintext.count <= UTMRemoteRelay.maxMessageSize else {
            fail(framer, .protocolError("message too large"))
            return false
        }
        inbound.append(plaintext)
        if flags & UTMRemoteRelay.finalRecordFlag != 0 {
            let message = inbound
            inbound = Data()
            // SwiftConnect stops reading on an empty message, and never sends one
            if !message.isEmpty {
                framer.deliverInput(data: message, message: NWProtocolFramer.Message(definition: Self.definition), isComplete: true)
            }
        }
        return true
    }

    // MARK: Output

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        guard stage == .ready, let key = sendKey else {
            fail(framer, .protocolError("sent before the session was ready"))
            return
        }
        var remaining = messageLength
        while remaining > 0 {
            let chunkSize = min(remaining, UTMRemoteRelay.maxRecordPayload)
            var chunk: Data?
            _ = framer.parseOutput(minimumIncompleteLength: chunkSize, maximumLength: chunkSize) { buffer, _ in
                guard let buffer = buffer, buffer.count >= chunkSize else {
                    return 0
                }
                chunk = Data(buffer.prefix(chunkSize))
                return chunkSize
            }
            guard let chunk = chunk else {
                fail(framer, .protocolError("cannot read outgoing data"))
                return
            }
            remaining -= chunkSize
            let isFinal = isComplete && remaining == 0
            guard writeRecord(framer, chunk, key: key, isFinal: isFinal) else {
                return
            }
            isSendingMessage = !isFinal
        }
        if messageLength == 0 && isComplete && isSendingMessage {
            if writeRecord(framer, Data(), key: key, isFinal: true) {
                isSendingMessage = false
            }
        }
    }

    private func writeRecord(_ framer: NWProtocolFramer.Instance, _ plaintext: Data, key: SymmetricKey, isFinal: Bool) -> Bool {
        var header = Data()
        header.append(bigEndian: UInt32(plaintext.count + UTMRemoteRelay.tagSize))
        header.append(isFinal ? UTMRemoteRelay.finalRecordFlag : 0)
        guard let box = try? ChaChaPoly.seal(plaintext, using: key, nonce: Self.nonce(sendCounter), authenticating: header) else {
            fail(framer, .protocolError("cannot encrypt"))
            return false
        }
        sendCounter += 1
        framer.writeOutput(data: header + box.ciphertext + box.tag)
        return true
    }

    // MARK: Cryptography

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        bytes.append(bigEndian: counter)
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    private func open(_ sealed: Data, key: SymmetricKey, counter: UInt64, header: Data) -> Data? {
        let ciphertext = sealed.prefix(sealed.count - UTMRemoteRelay.tagSize)
        let tag = sealed.suffix(UTMRemoteRelay.tagSize)
        guard let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce(counter), ciphertext: ciphertext, tag: tag) else {
            return nil
        }
        return try? ChaChaPoly.open(box, using: key, authenticating: header)
    }

    /// Derives the session keys from the key exchange and fixes the transcript both sides sign.
    private func deriveKeys(_ framer: NWProtocolFramer.Instance, clientShare: Data, clientNonce: Data, hostShare: Data, hostNonce: Data, peerShare: Data) -> Bool {
        guard let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerShare),
              let shared = try? ephemeral.sharedSecretFromKeyAgreement(with: peerKey) else {
            fail(framer, .peerAuthenticationFailed)
            return false
        }
        let isZero = shared.withUnsafeBytes { $0.allSatisfy { $0 == 0 } }
        guard !isZero else {
            fail(framer, .peerAuthenticationFailed)
            return false
        }
        transcript = Data(SHA256.hash(data: UTMRemoteRelay.transcriptLabel + clientShare + clientNonce + hostShare + hostNonce))
        let material = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: UTMRemoteRelay.keysLabel, outputByteCount: 128)
        let bytes = material.withUnsafeBytes { Data($0) }
        keys = Keys(hostHandshake: SymmetricKey(data: bytes[0..<32]),
                    clientHandshake: SymmetricKey(data: bytes[32..<64]),
                    clientToHost: SymmetricKey(data: bytes[64..<96]),
                    hostToClient: SymmetricKey(data: bytes[96..<128]))
        return true
    }

    /// Our certificate and our signature over `signing`, encrypted under a handshake key.
    private func sealIdentity(_ framer: NWProtocolFramer.Instance, signing: Data, key: SymmetricKey) -> Data? {
        guard let signature = session.identity.sign(signing) else {
            fail(framer, .unsupportedKey)
            return nil
        }
        var plaintext = Data()
        plaintext.append(bigEndian: UInt32(session.identity.certificate.count))
        plaintext.append(session.identity.certificate)
        plaintext.append(bigEndian: UInt32(signature.count))
        plaintext.append(signature)
        guard let box = try? ChaChaPoly.seal(plaintext, using: key, nonce: Self.nonce(0), authenticating: transcript) else {
            fail(framer, .protocolError("cannot encrypt"))
            return nil
        }
        return box.ciphertext + box.tag
    }

    /// The peer's verified certificate fingerprint, from its encrypted, signed identity.
    private func openIdentity(_ framer: NWProtocolFramer.Instance, sealed: Data, signed: Data, key: SymmetricKey) -> [UInt8]? {
        guard sealed.count >= UTMRemoteRelay.tagSize,
              let plaintext = open(sealed, key: key, counter: 0, header: transcript),
              plaintext.count >= 4 else {
            fail(framer, .peerAuthenticationFailed)
            return nil
        }
        let certificateSize = Int(plaintext.bigEndianUInt32(at: 0))
        guard plaintext.count >= 8 + certificateSize else {
            fail(framer, .peerAuthenticationFailed)
            return nil
        }
        let start = plaintext.startIndex
        let certificate = Data(plaintext[(start + 4)..<(start + 4 + certificateSize)])
        let signatureSize = Int(plaintext.bigEndianUInt32(at: 4 + certificateSize))
        guard plaintext.count == 8 + certificateSize + signatureSize else {
            fail(framer, .peerAuthenticationFailed)
            return nil
        }
        let signature = Data(plaintext.suffix(signatureSize))
        guard let fingerprint = UTMRemoteRelayIdentity.verify(certificate: certificate, signature: signature, data: signed) else {
            fail(framer, .peerAuthenticationFailed)
            return nil
        }
        return fingerprint
    }

    private func fail(_ framer: NWProtocolFramer.Instance, _ error: UTMRemoteRelayError) {
        guard stage != .failed else {
            return
        }
        stage = .failed
        session?.setFailure(error)
        framer.markFailed(error: .posix(.ECONNABORTED))
        let session = session
        DispatchQueue.global(qos: .userInitiated).async {
            session?.cancelConnection()
        }
    }
}

// MARK: - Host control connection

/// Keeps UTM registered with a relay and turns each session the relay offers into a connection
/// for the remote server. Reconnects with backoff until stopped.
@available(macOS 12.3, iOS 15.4, *)
final class UTMRemoteRelayHost {
    enum Status: Equatable {
        case stopped
        case connecting
        case connected
        case disconnected(String)
    }

    private enum Frame: UInt8 {
        case incoming = 1
        case refuse = 2
        case ping = 3
        case pong = 4
    }

    let address: UTMRemoteRelayAddress
    private let token: Data
    private let identity: UTMRemoteRelayIdentity
    private let queue = DispatchQueue(label: "UTM Remote Relay Host")

    /// Called on an internal queue whenever the control connection changes state.
    var statusHandler: ((Status) -> Void)?
    /// Called on an internal queue with a connection for each client the relay pairs with us.
    var sessionHandler: ((NWConnection, UTMRemoteRelaySession) -> Void)?

    private var control: NWConnection?
    private var generation = 0
    private var isStopped = true
    private var backoff: TimeInterval = 1
    private var sessionKey = Data()
    private var sendSequence: UInt64 = 0
    private var receiveSequence: UInt64 = 0
    private var pingTimer: DispatchSourceTimer?
    private var lastHeard = Date()

    init(address: UTMRemoteRelayAddress, token: String, identity: UTMRemoteRelayIdentity) {
        self.address = address
        self.token = Data(token.utf8)
        self.identity = identity
    }

    func start() {
        queue.async { [self] in
            guard isStopped else {
                return
            }
            isStopped = false
            backoff = 1
            connect()
        }
    }

    func stop() {
        queue.async { [self] in
            isStopped = true
            disconnect()
            statusHandler?(.stopped)
        }
    }

    private func connect() {
        generation += 1
        let current = generation
        statusHandler?(.connecting)
        let connection = NWConnection(to: address.endpoint, using: UTMRemoteRelay.tcpParameters())
        control = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self, self.generation == current else {
                return
            }
            switch state {
            case .ready:
                self.register(on: connection, generation: current)
            case .waiting(let error):
                self.retry(after: error.localizedDescription)
            case .failed(let error):
                self.retry(after: error.localizedDescription)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func disconnect() {
        generation += 1
        pingTimer?.cancel()
        pingTimer = nil
        control?.cancel()
        control = nil
    }

    private func retry(after reason: String) {
        disconnect()
        guard !isStopped else {
            return
        }
        statusHandler?(.disconnected(reason))
        let delay = backoff * Double.random(in: 0.5...1.5)
        backoff = min(backoff * 2, 30)
        let current = generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, !self.isStopped, self.generation == current else {
                return
            }
            self.connect()
        }
    }

    private func register(on connection: NWConnection, generation current: Int) {
        let hostID = Data(identity.fingerprint)
        let hostNonce = UTMRemoteRelay.randomData(UTMRemoteRelay.nonceSize)
        connection.send(content: UTMRemoteRelay.magicHost + hostID + hostNonce, completion: .idempotent)
        receive(on: connection, count: UTMRemoteRelay.nonceSize + UTMRemoteRelay.proofSize, generation: current) { [self] data in
            let relayNonce = data.prefix(UTMRemoteRelay.nonceSize)
            let proof = data.suffix(UTMRemoteRelay.proofSize)
            guard UTMRemoteRelay.constantTimeEqual(proof, UTMRemoteRelay.mac(token, Data("relay-host".utf8), hostID, hostNonce, relayNonce)) else {
                retry(after: UTMRemoteRelayError.relayAuthenticationFailed.localizedDescription)
                return
            }
            connection.send(content: UTMRemoteRelay.mac(token, Data("host".utf8), hostID, hostNonce, relayNonce), completion: .idempotent)
            sessionKey = UTMRemoteRelay.mac(token, Data("host-session".utf8), hostID, hostNonce, relayNonce)
            sendSequence = 0
            receiveSequence = 0
            backoff = 1
            lastHeard = Date()
            statusHandler?(.connected)
            startPinging(on: connection, generation: current)
            readFrame(on: connection, generation: current)
        }
    }

    private func receive(on connection: NWConnection, count: Int, generation current: Int, handler: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, isComplete, error in
            guard let self = self, self.generation == current else {
                return
            }
            if let data = data, data.count == count {
                self.lastHeard = Date()
                handler(data)
            } else {
                self.retry(after: error?.localizedDescription ?? NSLocalizedString("The relay closed the connection.", comment: "UTMRemoteRelay"))
            }
        }
    }

    private func readFrame(on connection: NWConnection, generation current: Int) {
        receive(on: connection, count: 3, generation: current) { [self] header in
            let length = Int(header[header.startIndex + 1]) << 8 | Int(header[header.startIndex + 2])
            receive(on: connection, count: length + UTMRemoteRelay.tagSize, generation: current) { [self] rest in
                let payload = Data(rest.prefix(length))
                let tag = rest.suffix(UTMRemoteRelay.tagSize)
                var sequence = Data()
                sequence.append(bigEndian: receiveSequence)
                receiveSequence += 1
                let expected = UTMRemoteRelay.mac(sessionKey, Data("relay->host".utf8), sequence, header + payload).prefix(UTMRemoteRelay.tagSize)
                guard UTMRemoteRelay.constantTimeEqual(tag, expected), let frame = Frame(rawValue: header[header.startIndex]) else {
                    retry(after: NSLocalizedString("The relay sent an invalid message.", comment: "UTMRemoteRelay"))
                    return
                }
                handle(frame, payload: payload, on: connection)
                readFrame(on: connection, generation: current)
            }
        }
    }

    private func handle(_ frame: Frame, payload: Data, on connection: NWConnection) {
        switch frame {
        case .incoming:
            guard payload.count >= UTMRemoteRelay.sessionIDSize else {
                return
            }
            let sessionID = Data(payload.prefix(UTMRemoteRelay.sessionIDSize))
            let proof = UTMRemoteRelay.mac(sessionKey, Data("accept".utf8), sessionID)
            let session = UTMRemoteRelaySession(role: .host(sessionID: sessionID, acceptProof: proof), identity: identity)
            sessionHandler?(session.makeConnection(to: address), session)
        case .ping:
            send(.pong, payload: payload, on: connection)
        case .pong, .refuse:
            break
        }
    }

    private func send(_ frame: Frame, payload: Data, on connection: NWConnection) {
        var message = Data([frame.rawValue])
        message.append(bigEndian: UInt16(payload.count))
        message.append(payload)
        var sequence = Data()
        sequence.append(bigEndian: sendSequence)
        sendSequence += 1
        message.append(UTMRemoteRelay.mac(sessionKey, Data("host->relay".utf8), sequence, message).prefix(UTMRemoteRelay.tagSize))
        connection.send(content: message, completion: .idempotent)
    }

    /// Pings the relay and gives up on a control connection that has gone quiet.
    private func startPinging(on connection: NWConnection, generation current: Int) {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.generation == current else {
                return
            }
            if Date().timeIntervalSince(self.lastHeard) > 45 {
                self.retry(after: NSLocalizedString("The relay stopped responding.", comment: "UTMRemoteRelay"))
                return
            }
            var clock = Data()
            clock.append(bigEndian: UInt64(Date().timeIntervalSince1970 * 1_000_000_000))
            self.send(.ping, payload: clock, on: connection)
        }
        timer.resume()
        pingTimer = timer
    }
}

// MARK: - Helpers

private extension Data {
    mutating func append<T: FixedWidthInteger>(bigEndian value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func bigEndianUInt32(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return self[start..<(start + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
