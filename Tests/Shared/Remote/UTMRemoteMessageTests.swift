//
// Copyright © 2026 Turing Software, LLC. All rights reserved.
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

#if WITH_SERVER
import Network
import XCTest
import SwiftConnect
@testable import UTM

/// The messages exchanged between UTM Remote and the server survive the binary
/// encoding both sides use. The Codable messages resolve to the synchronous
/// encode and decode overloads; the protocol itself lives in SwiftConnect.
///
/// The server side exists only in the macOS app, so the iOS bundle leaves this out.
final class UTMRemoteMessageTests: XCTestCase {
    func testFlClashCommandsAreAppendedAndContainOnlyPresentationFields() throws {
        typealias Control = UTMRemoteMessageServer.FlClashControl
        XCTAssertEqual(UTMRemoteMessageServer.sendDisplayKeys.rawValue, 29)
        XCTAssertEqual(Control.id.rawValue, 30)
        XCTAssertTrue(UTMCapabilities.current.contains(.hasFlClashControls))
        let id = UUID()
        for action: Control.Action in [.groups, .delay(group: "Region", node: "Tokyo"),
                                      .select(group: "Region", node: "Tokyo", reconnect: true),
                                      .connections, .disconnect(3), .profiles, .use(id), .reload, .update(id)] {
            let request = Control.Request(id: id, action: action)
            let decoded = try Control.Request.decode(try request.encode())
            XCTAssertEqual(decoded.id, id)
            XCTAssertEqual(String(describing: decoded.action), String(describing: action))
        }
        let group = UTMFlClashGroup(name: "Region", kind: "Selector", current: "Tokyo", fixed: nil, providers: false,
                                     nodes: [.init(name: "Tokyo", kind: "Socks5")])
        let reply = Control.Reply(groups: [group], delay: 35,
                                  profiles: [.init(id: id, name: "Example", active: true, canUpdate: true)],
                                  connections: .init(rows: [], upload: 5, download: 20))
        let result = try Control.Reply.decode(try reply.encode())
        XCTAssertEqual(result.profiles?.first?.id, id)
        XCTAssertEqual(result.groups?.first?.current, "Tokyo")
        XCTAssertEqual(result.delay, 35)
        XCTAssertEqual(result.connections?.download, 20)
    }

    func testServerHandshakeRoundTrips() throws {
        let request = UTMRemoteMessageServer.ServerHandshake.Request(version: 1, password: "secret")
        let decodedRequest = try UTMRemoteMessageServer.ServerHandshake.Request.decode(try request.encode())
        XCTAssertEqual(decodedRequest.version, 1)
        XCTAssertEqual(decodedRequest.password, "secret")

        let reply = UTMRemoteMessageServer.ServerHandshake.Reply(version: 1, isAuthenticated: true, capabilities: [.isAarch64, .hasHypervisorSupport], model: "Mac14,6")
        let decodedReply = try UTMRemoteMessageServer.ServerHandshake.Reply.decode(try reply.encode())
        XCTAssertTrue(decodedReply.isAuthenticated)
        XCTAssertEqual(decodedReply.capabilities, [.isAarch64, .hasHypervisorSupport])
        XCTAssertEqual(decodedReply.model, "Mac14,6")
    }

    func testOptionalPasswordRoundTripsAsNil() throws {
        let request = UTMRemoteMessageServer.ServerHandshake.Request(version: 2, password: nil)
        let decoded = try UTMRemoteMessageServer.ServerHandshake.Request.decode(try request.encode())
        XCTAssertNil(decoded.password)
    }

    func testVirtualMachineInformationRoundTrips() throws {
        let id = UUID()
        let info = UTMRemoteMessageServer.VirtualMachineInformation(id: id, name: "VM", path: "/VMs/VM.utm", isShortcut: true, isSuspended: false, isTakeoverAllowed: true, backend: .qemu, state: .paused, mountedDrives: ["drive0": "disc.iso"])
        let reply = UTMRemoteMessageServer.GetVirtualMachineInformation.Reply(informations: [info])
        let decoded = try UTMRemoteMessageServer.GetVirtualMachineInformation.Reply.decode(try reply.encode())
        let result = try XCTUnwrap(decoded.informations.first)
        XCTAssertEqual(result.id, id)
        XCTAssertEqual(result.name, "VM")
        XCTAssertEqual(result.backend, .qemu)
        XCTAssertEqual(result.state, .paused)
        XCTAssertEqual(result.mountedDrives, ["drive0": "disc.iso"])
        XCTAssertTrue(result.isShortcut && result.isTakeoverAllowed && !result.isSuspended)
    }

    func testEmptyMessagesRoundTrip() throws {
        _ = try UTMRemoteMessageServer.ListVirtualMachines.Request.decode(try UTMRemoteMessageServer.ListVirtualMachines.Request().encode())
        let reply = UTMRemoteMessageServer.ListVirtualMachines.Reply(ids: [UUID(), UUID()])
        let decoded = try UTMRemoteMessageServer.ListVirtualMachines.Reply.decode(try reply.encode())
        XCTAssertEqual(decoded.ids, reply.ids)
    }

    /// A whole QEMU configuration travels inside a reply, decoded without a bundle on disk.
    @MainActor func testQemuConfigurationRoundTrips() throws {
        let config = UTMQemuConfiguration()
        config.information.name = "Remote"
        config.system.architecture = .aarch64
        config.system.target = QEMUTarget_aarch64.virt
        config.reset(forArchitecture: .aarch64, target: QEMUTarget_aarch64.virt)
        config.system.memorySize = 2048
        var drive = UTMQemuConfigurationDrive(forArchitecture: .aarch64, target: QEMUTarget_aarch64.virt)
        drive.sizeMib = 1024
        config.drives = [drive]
        let reply = UTMRemoteMessageServer.GetQEMUConfiguration.Reply(configuration: config)
        let decoded = try UTMRemoteMessageServer.GetQEMUConfiguration.Reply.decode(try reply.encode())
        XCTAssertEqual(decoded.configuration.information.name, "Remote")
        XCTAssertEqual(decoded.configuration.system.memorySize, 2048)
        XCTAssertEqual(decoded.configuration.drives.count, 1)
        XCTAssertEqual(decoded.configuration.drives.first?.id, drive.id)
    }

    /// Optional fields added to OpenDisplay and VirtualMachineInformation decode cleanly when sent by an older peer.
    func testBackwardCompatibleOptionalDisplayAndVMFields() throws {
        struct LegacyOpenDisplayRequest: Serializable, Codable {
            let id: UUID
            let codecs: [String]
            let maxWidth: Int
            let maxHeight: Int
            let frameRate: Int
        }
        struct LegacyOpenDisplayReply: Serializable, Codable {
            let codec: String
            let width: Int
            let height: Int
            let canShareClipboard: Bool?
        }

        let id = UUID()
        let legacyReq = LegacyOpenDisplayRequest(id: id, codecs: ["hevc", "h264"], maxWidth: 1920, maxHeight: 1080, frameRate: 60)
        let upgradedReq = try UTMRemoteMessageServer.OpenDisplay.Request.decode(try legacyReq.encode())
        XCTAssertEqual(upgradedReq.id, id)
        XCTAssertNil(upgradedReq.bitrate)

        let modernReq = UTMRemoteMessageServer.OpenDisplay.Request(id: id, codecs: ["hevc"], maxWidth: 2556, maxHeight: 2556, frameRate: 60, bitrate: 2_000_000)
        let downgradedReq = try LegacyOpenDisplayRequest.decode(try modernReq.encode())
        XCTAssertEqual(downgradedReq.maxWidth, 2556)
        let roundTrippedReq = try UTMRemoteMessageServer.OpenDisplay.Request.decode(try modernReq.encode())
        XCTAssertEqual(roundTrippedReq.bitrate, 2_000_000)

        let legacyReply = LegacyOpenDisplayReply(codec: "hevc", width: 1920, height: 1200, canShareClipboard: true)
        let upgradedReply = try UTMRemoteMessageServer.OpenDisplay.Reply.decode(try legacyReply.encode())
        XCTAssertNil(upgradedReply.usesFlClash)

        let modernReply = UTMRemoteMessageServer.OpenDisplay.Reply(codec: "hevc", width: 1920, height: 1200, canShareClipboard: true, usesFlClash: true)
        let downgradedReply = try LegacyOpenDisplayReply.decode(try modernReply.encode())
        XCTAssertEqual(downgradedReply.codec, "hevc")
        let roundTrippedReply = try UTMRemoteMessageServer.OpenDisplay.Reply.decode(try modernReply.encode())
        XCTAssertEqual(roundTrippedReply.usesFlClash, true)
    }

    /// Re-entrant RPCs (e.g. server sends `ListHasChanged` and the client handler calls `GetVirtualMachineInformation`
    /// back on the same connection before returning) must complete without deadlocking.
    func testPeerResolvesReentrantRPCWithoutDeadlock() async throws {
        let vmID = UUID()
        let pipe = InMemoryDuplexPipe()

        final class ServerHandler: LocalInterface, @unchecked Sendable {
            let vmID: UUID
            init(vmID: UUID) { self.vmID = vmID }
            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                switch message {
                case .getVirtualMachineInformation:
                    let req = try UTMRemoteMessageServer.GetVirtualMachineInformation.Request.decode(data)
                    let infos = req.ids.map {
                        UTMRemoteMessageServer.VirtualMachineInformation(
                            id: $0, name: "NestedVM", path: "/Nested.utm", isShortcut: false,
                            isSuspended: false, isTakeoverAllowed: false, backend: .apple,
                            state: .started, mountedDrives: [:], usesFlClash: true
                        )
                    }
                    return try UTMRemoteMessageServer.GetVirtualMachineInformation.Reply(informations: infos).encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }
        }

        final class ClientHandler: LocalInterface, @unchecked Sendable {
            var serverPeer: UTMRemotePeer<UTMRemoteMessageClient>?
            var fetchedNames: [String] = []
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data {
                switch message {
                case .listHasChanged:
                    let req = try UTMRemoteMessageClient.ListHasChanged.Request.decode(data)
                    let reply = try await UTMRemoteMessageServer.GetVirtualMachineInformation.send(
                        .init(ids: req.ids),
                        to: serverPeer!
                    )
                    fetchedNames = reply.informations.map(\.name)
                    return try UTMRemoteMessageClient.ListHasChanged.Reply().encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }
        }

        let serverHandler = ServerHandler(vmID: vmID)
        let clientHandler = ClientHandler()
        let serverPeer = UTMRemotePeer(incoming: pipe.serverIncoming, send: pipe.serverSend, close: pipe.close, localInterface: serverHandler)
        let clientPeer = UTMRemotePeer(incoming: pipe.clientIncoming, send: pipe.clientSend, close: pipe.close, localInterface: clientHandler)
        clientHandler.serverPeer = clientPeer
        defer {
            serverPeer.close()
            clientPeer.close()
        }

        _ = try await UTMRemoteClient.withDeadline(2) {
            try await UTMRemoteMessageClient.ListHasChanged.send(.init(ids: [vmID]), to: serverPeer)
        }
        XCTAssertEqual(clientHandler.fetchedNames, ["NestedVM"])
    }

    /// Slow control RPCs (like FlClash delay probing) must not block ordered DisplayFrame delivery or ACKs,
    /// and synchronously enqueued frames must arrive in strict monotonic frameNumber order.
    func testPeerPreservesFrameFIFOOrderWhileSlowControlRPCRuns() async throws {
        let vmID = UUID()
        let pipe = InMemoryDuplexPipe()
        let slowStarted = expectation(description: "slow RPC entered")
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()

        final class ServerHandler: LocalInterface, @unchecked Sendable {
            let slowStarted: XCTestExpectation
            let releaseStream: AsyncStream<Void>
            init(slowStarted: XCTestExpectation, releaseStream: AsyncStream<Void>) {
                self.slowStarted = slowStarted
                self.releaseStream = releaseStream
            }
            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                switch message {
                case .flClashControl:
                    slowStarted.fulfill()
                    for await _ in releaseStream { break }
                    return try UTMRemoteMessageServer.FlClashControl.Reply(delay: 42).encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }
        }

        actor ReceivedFrames {
            var numbers: [UInt32] = []
            func append(_ n: UInt32) { numbers.append(n) }
        }
        let received = ReceivedFrames()

        final class ClientHandler: LocalInterface, @unchecked Sendable {
            let received: ReceivedFrames
            init(received: ReceivedFrames) { self.received = received }
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data {
                switch message {
                case .displayFrame:
                    let frame = try UTMRemoteMessageClient.DisplayFrame.Request.decode(data)
                    await received.append(frame.frameNumber)
                    return Data()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }
        }

        let serverPeer = UTMRemotePeer(incoming: pipe.serverIncoming, send: pipe.serverSend, close: pipe.close, localInterface: ServerHandler(slowStarted: slowStarted, releaseStream: releaseStream))
        let clientPeer = UTMRemotePeer(incoming: pipe.clientIncoming, send: pipe.clientSend, close: pipe.close, localInterface: ClientHandler(received: received))
        defer {
            releaseContinuation.finish()
            serverPeer.close()
            clientPeer.close()
        }

        let slowCall = Task {
            try await UTMRemoteMessageServer.FlClashControl.send(
                .init(id: vmID, action: .delay(group: "Proxy", node: "HK")),
                to: clientPeer
            )
        }
        await fulfillment(of: [slowStarted], timeout: 2.0)

        var acks: [UTMRemotePeer<UTMRemoteMessageServer>.EnqueuedReply] = []
        for n in UInt32(0)..<32 {
            let frame = UTMRemoteMessageClient.DisplayFrame.Request(
                id: vmID, frameNumber: n, captureTime: UInt64(n), pointerSequence: 0,
                isKeyframe: n == 0, parameterSets: [], data: Data([UInt8(n)])
            )
            acks.append(serverPeer.enqueuePreencoded(id: UTMRemoteMessageClient.DisplayFrame.id.rawValue, data: frame.encode()))
        }
        // All 32 frame ACKs must finish while the slow RPC is still suspended on the server.
        try await UTMRemoteClient.withDeadline(2.0) {
            for ack in acks {
                _ = try await ack.wait()
            }
        }
        let delivered = await received.numbers
        XCTAssertEqual(delivered, Array(0..<32))
        releaseContinuation.finish()
        let slowReply = try await slowCall.value
        XCTAssertEqual(slowReply.delay, 42)
    }

    /// Clean stream EOF (when NWConnection cancels without throwing an error) must fail pending requests immediately.
    func testPeerFailsPendingRequestsWhenStreamEndsCleanly() async {
        let pipe = InMemoryDuplexPipe()
        final class HangingServer: LocalInterface, @unchecked Sendable {
            let arrived = DispatchSemaphore(value: 0)
            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                arrived.signal()
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return Data()
            }
        }
        final class IdleClient: LocalInterface, @unchecked Sendable {
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data { Data() }
        }
        let server = HangingServer()
        let serverPeer = UTMRemotePeer(incoming: pipe.serverIncoming, send: pipe.serverSend, close: pipe.close, localInterface: server)
        let clientPeer = UTMRemotePeer(incoming: pipe.clientIncoming, send: pipe.clientSend, close: pipe.close, localInterface: IdleClient())

        let pending = Task {
            try await UTMRemoteMessageServer.ListVirtualMachines.send(.init(), to: clientPeer)
        }
        _ = await Task.detached { server.arrived.wait(timeout: .now() + 1) }.value
        pipe.close()

        do {
            _ = try await UTMRemoteClient.withDeadline(1.0) {
                try await pending.value
            }
            XCTFail("Expected connectionClosed when stream ended")
        } catch is UTMRemoteClient.NoAnswer {
            XCTFail("Pending request hung after clean stream finish instead of failing immediately")
        } catch {
            // Expected failure
        }
        serverPeer.close()
        clientPeer.close()
    }

    /// Pointer moves and scroll deltas pipeline up to `maxInFlightContinuous` without waiting on RTT, coalesce
    /// excess moves and scroll steps once the window is full, and preserve exact click/key causal wire order.
    func testInputSenderPipelinesMovesCoalescesOverflowAndPreservesClickKeyOrder() async throws {
        final class MockInputTransport: UTMRemoteInputTransport, @unchecked Sendable {
            let supportsDisplayKeySequences = true
            private let lock = NSLock()
            private(set) var wireLog: [String] = []
            private var ackGates: [AsyncStream<Void>.Continuation] = []
            var onWireEnqueue: ((Int) -> Void)?

            private func record(_ entry: String) -> AsyncStream<Void> {
                let (stream, cont) = AsyncStream<Void>.makeStream()
                lock.lock()
                wireLog.append(entry)
                let count = wireLog.count
                ackGates.append(cont)
                let callback = onWireEnqueue
                lock.unlock()
                callback?(count)
                return stream
            }

            func releaseNextAck() {
                lock.lock()
                let gate = ackGates.isEmpty ? nil : ackGates.removeFirst()
                lock.unlock()
                gate?.finish()
            }

            func releaseAllAcks() {
                lock.lock()
                let gates = ackGates
                ackGates.removeAll()
                lock.unlock()
                for gate in gates {
                    gate.finish()
                }
            }

            func enqueueDisplayPointer(id: UUID, sequence: UInt32, x: Double, y: Double, buttons: Int) throws -> @Sendable () async throws -> Void {
                let stream = record("ptr:\(sequence):\(Int((x * 100).rounded())):\(buttons)")
                return {
                    for await _ in stream { break }
                }
            }

            func enqueueDisplayScroll(id: UUID, deltaX: Double, deltaY: Double, isLines: Bool) throws -> @Sendable () async throws -> Void {
                let stream = record("scr:\(Int(deltaX.rounded())):\(Int(deltaY.rounded()))")
                return {
                    for await _ in stream { break }
                }
            }

            func sendDisplayKey(id: UUID, scanCode: Int, isDown: Bool) async throws {}

            func sendDisplayKeys(id: UUID, keys: [(scanCode: Int, isDown: Bool)]) async throws {
                lock.lock()
                wireLog.append("keys:" + keys.map { "\($0.scanCode):\($0.isDown ? "d" : "u")" }.joined(separator: ","))
                let count = wireLog.count
                let callback = onWireEnqueue
                lock.unlock()
                callback?(count)
            }

            func sendDisplayText(id: UUID, text: String) async throws {}
            func pasteDisplayClipboard(id: UUID, text: String?, pastes: Bool) async throws -> String? { nil }
            func copyDisplayClipboard(id: UUID) async throws -> String? { nil }
        }

        let transport = MockInputTransport()
        let meter = UTMRemoteTrafficMeter()
        let sender = UTMRemoteInputSender(id: UUID(), server: transport, traffic: meter)

        let limit = UTMRemoteInputSender.maxInFlightContinuous
        // Simulate `limit` (8) trackpad/mouse frames arriving across separate UI frames while 0 ACKs have returned:
        // every one of the 8 frames must go onto the wire immediately without waiting for an RTT!
        for step in 1...limit {
            let sent = expectation(description: "frame \(step) sent without waiting for previous ACK")
            transport.onWireEnqueue = { count in
                if count == step {
                    sent.fulfill()
                }
            }
            sender.send(.pointer(CGPoint(x: Double(step) / 100.0, y: 0.5), buttons: 0))
            await fulfillment(of: [sent], timeout: 1.0)
        }
        transport.onWireEnqueue = nil
        XCTAssertEqual(transport.wireLog.count, limit)
        XCTAssertEqual(transport.wireLog.first, "ptr:1:1:0")
        XCTAssertEqual(transport.wireLog.last, "ptr:\(limit):\(limit):0")

        // Now all 8 pipeline slots are occupied with 0 ACKs returned: moves 9..20 must coalesce into one latest move (x=20).
        for step in (limit + 1)...20 {
            sender.send(.pointer(CGPoint(x: Double(step) / 100.0, y: 0.5), buttons: 0))
        }

        // While the window is still full, queue a button click (down + up), 3 scroll steps (which should sum),
        // and a key tap: none of the button transitions may be overwritten by coalescing.
        sender.send(.pointer(CGPoint(x: 0.25, y: 0.5), buttons: 1))
        sender.send(.pointer(CGPoint(x: 0.25, y: 0.5), buttons: 0))
        sender.send(.scroll(deltaX: 1, deltaY: -4, isLines: false))
        sender.send(.scroll(deltaX: 2, deltaY: -6, isLines: false))
        sender.send(.scroll(deltaX: 3, deltaY: -10, isLines: false))
        sender.send(.keys([(0x1E, true), (0x1E, false)]))

        let allDelivered = expectation(description: "coalesced move, click, summed scroll, and key delivered in order")
        // Expected remaining items: 1 coalesced move (x=20) + 2 click transitions + 1 summed scroll + 1 key batch = limit + 5
        let expectedTotal = limit + 5
        transport.onWireEnqueue = { count in
            if count == expectedTotal {
                allDelivered.fulfill()
            }
        }
        // Releasing 4 in-flight ACKs frees 4 slots for the 4 continuous events (coalesced move, down, up, scroll),
        // allowing `drain()` to reach and send `.keys` immediately in exact causal order.
        for _ in 0..<4 {
            transport.releaseNextAck()
        }
        await fulfillment(of: [allDelivered], timeout: 1.0)
        transport.releaseAllAcks()

        let tail = Array(transport.wireLog.suffix(5))
        XCTAssertEqual(tail, [
            "ptr:9:20:0",
            "ptr:10:25:1",
            "ptr:11:25:0",
            "scr:6:-20",
            "keys:30:d,30:u",
        ])
    }

    /// Malformed 10-byte ULEB128 tokens (setting the 64-bit sign bit or overflowing 63 bits) and zero tokens
    /// must be rejected as protocol errors before dispatch instead of trapping in `encodeULEB128`.
    func testPeerRejectsZeroAndOverflowULEB128TokensWithoutCrashing() async throws {
        let pipe = InMemoryDuplexPipe()
        final class GuardedServer: LocalInterface, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var errors = 0
            private(set) var dispatched = 0
            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                lock.lock()
                dispatched += 1
                lock.unlock()
                return try UTMRemoteMessageServer.ListVirtualMachines.Reply(ids: []).encode()
            }
            func handle(error: Error) {
                lock.lock()
                errors += 1
                lock.unlock()
            }
        }
        final class IdleClient: LocalInterface, @unchecked Sendable {
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data { Data() }
        }
        let server = GuardedServer()
        let serverPeer = UTMRemotePeer(incoming: pipe.serverIncoming, send: pipe.serverSend, close: pipe.close, localInterface: server)
        let clientPeer = UTMRemotePeer(incoming: pipe.clientIncoming, send: pipe.clientSend, close: pipe.close, localInterface: IdleClient())
        defer {
            serverPeer.close()
            clientPeer.close()
        }

        let listID = UTMRemoteMessageServer.listVirtualMachines.rawValue
        // 1. 10th byte sets bit 63 (would become Int.min if unguarded)
        try await pipe.clientSend(Data([listID, 0x00, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]))
        // 2. 10th byte sets bit 64 (would truncate to 0 if unguarded)
        try await pipe.clientSend(Data([listID, 0x00, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]))
        // 3. Token == 0 on an incoming request
        try await pipe.clientSend(Data([listID, 0x00, 0x00]))

        let valid = try await UTMRemoteMessageServer.ListVirtualMachines.send(.init(), to: clientPeer)
        XCTAssertTrue(valid.ids.isEmpty)
        XCTAssertEqual(server.errors, 3)
        XCTAssertEqual(server.dispatched, 1)
    }

    /// Display open/close/configuration and clipboard messages must execute in strict stream order behind
    /// pipelined pointer/key events so a background `closeDisplay` cannot overtake a fast foreground `openDisplay`.
    func testDisplayLifecycleAndClipboardMessagesPreserveStreamOrder() {
        let ordered: [UTMRemoteMessageServer] = [
            .openDisplay, .closeDisplay, .configureDisplay, .configureDisplayAudio,
            .sendDisplayPointer, .sendDisplayScroll, .sendDisplayKey, .sendDisplayText,
            .pasteDisplayClipboard, .copyDisplayClipboard, .sendDisplayKeys,
        ]
        for message in ordered {
            XCTAssertTrue(message.isOrderedStreamMessage, "\(message) must preserve stream order")
        }
        XCTAssertFalse(UTMRemoteMessageServer.flClashControl.isOrderedStreamMessage)
        XCTAssertFalse(UTMRemoteMessageServer.listVirtualMachines.isOrderedStreamMessage)
    }

    @MainActor
    func testRemoteSendEnqueuesSynchronouslyBeforeEnqueueCloseDisplay() async throws {
        final class RecordingServer: LocalInterface, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var received: [UTMRemoteMessageServer] = []
            var onClose: (() -> Void)?

            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                lock.lock()
                received.append(message)
                let closeCallback = message == .closeDisplay ? onClose : nil
                lock.unlock()
                closeCallback?()
                switch message {
                case .openDisplay:
                    return try UTMRemoteMessageServer.OpenDisplay.Reply(
                        codec: "avc1",
                        width: 1280,
                        height: 720,
                        canShareClipboard: true
                    ).encode()
                case .closeDisplay:
                    return try UTMRemoteMessageServer.CloseDisplay.Reply().encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }

            func handle(error: Error) {}
        }

        final class StubClientLocal: LocalInterface, @unchecked Sendable {
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data { Data() }
            func handle(error: Error) {}
        }

        let pipe = InMemoryDuplexPipe()
        defer { pipe.close() }
        let server = RecordingServer()
        let closed = expectation(description: "closeDisplay arrived after openDisplay")
        server.onClose = { closed.fulfill() }

        let serverPeer = UTMRemotePeer(
            incoming: pipe.serverIncoming,
            send: pipe.serverSend,
            close: pipe.close,
            localInterface: server
        )
        let clientPeer = UTMRemotePeer(
            incoming: pipe.clientIncoming,
            send: pipe.clientSend,
            close: pipe.close,
            localInterface: StubClientLocal()
        )
        _ = serverPeer

        let dummyConnection = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        let remote = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        let vmID = UUID()

        let waitOpen = try remote.enqueueOpenDisplay(id: vmID, codecs: ["avc1"], maxWidth: 1280, maxHeight: 720, frameRate: 60)
        let waitClose = try remote.enqueueCloseDisplay(id: vmID)
        try await waitClose()
        _ = try await waitOpen()
        await fulfillment(of: [closed], timeout: 2.0)
        XCTAssertEqual(server.received, [.openDisplay, .closeDisplay])
    }

    @MainActor
    func testPausedDisplayReconnectKeepsStreamStoppedUntilForegroundResume() async throws {
        final class RecordingServer: LocalInterface, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var received: [UTMRemoteMessageServer] = []
            private var gatedOpen = false
            private var isGateReleased = false
            private var openGate: CheckedContinuation<Void, Never>?
            var onGatedOpenParked: (() -> Void)?
            var onClose: (() -> Void)?

            func armOpenGate() {
                lock.lock()
                gatedOpen = true
                isGateReleased = false
                openGate = nil
                lock.unlock()
            }

            func releaseOpenGate() {
                lock.lock()
                isGateReleased = true
                let gate = openGate
                openGate = nil
                lock.unlock()
                gate?.resume()
            }

            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                lock.lock()
                received.append(message)
                let shouldGate = (message == .openDisplay && gatedOpen)
                if shouldGate {
                    gatedOpen = false
                }
                let closeCallback = message == .closeDisplay ? onClose : nil
                if closeCallback != nil {
                    onClose = nil
                }
                lock.unlock()
                closeCallback?()
                if shouldGate {
                    await withCheckedContinuation { continuation in
                        lock.lock()
                        if isGateReleased {
                            lock.unlock()
                            continuation.resume()
                            return
                        }
                        openGate = continuation
                        let parked = onGatedOpenParked
                        onGatedOpenParked = nil
                        lock.unlock()
                        parked?()
                    }
                }
                switch message {
                case .openDisplay:
                    return try UTMRemoteMessageServer.OpenDisplay.Reply(
                        codec: "avc1",
                        width: 1280,
                        height: 720,
                        canShareClipboard: true
                    ).encode()
                case .listVirtualMachines:
                    return try UTMRemoteMessageServer.ListVirtualMachines.Reply(ids: []).encode()
                case .configureDisplayAudio:
                    return try UTMRemoteMessageServer.ConfigureDisplayAudio.Reply(unavailableReason: nil).encode()
                case .configureDisplay:
                    return try UTMRemoteMessageServer.ConfigureDisplay.Reply(diagnostics: "{}").encode()
                case .closeDisplay:
                    return try UTMRemoteMessageServer.CloseDisplay.Reply().encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }

            func handle(error: Error) {}
        }

        final class StubClientLocal: LocalInterface, @unchecked Sendable {
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data { Data() }
            func handle(error: Error) {}
        }

        let pipe = InMemoryDuplexPipe()
        defer { pipe.close() }
        let server = RecordingServer()
        let pausedClose = expectation(description: "pauseForBackground sent closeDisplay")
        server.onClose = { pausedClose.fulfill() }

        let serverPeer = UTMRemotePeer(
            incoming: pipe.serverIncoming,
            send: pipe.serverSend,
            close: pipe.close,
            localInterface: server
        )
        let clientPeer = UTMRemotePeer(
            incoming: pipe.clientIncoming,
            send: pipe.clientSend,
            close: pipe.close,
            localInterface: StubClientLocal()
        )
        _ = serverPeer

        let dummyConnection = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        let remote1 = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        let remote2 = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        let vmID = UUID()

        // 1. Active display enters background, then reconnects in background before returning to foreground.
        let display = UTMRemoteAppleDisplay(id: vmID, name: "VM", server: remote1)
        defer { display.close() }
        try await display.open(frameRate: 60, bitrate: 0)
        display.setAudioEnabled(true)
        display.pauseForBackground()
        await fulfillment(of: [pausedClose], timeout: 2.0)
        XCTAssertNil(UTMRemoteAppleDisplay.display(for: vmID))

        try await display.reopen(on: remote2, timeout: 2.0)
        XCTAssertTrue(display.server === remote2)
        XCTAssertNil(UTMRemoteAppleDisplay.display(for: vmID))
        let waitBarrier = try remote2.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await waitBarrier()

        let whilePaused = server.received.filter { [.openDisplay, .configureDisplayAudio, .closeDisplay].contains($0) }
        XCTAssertEqual(whilePaused, [.openDisplay, .configureDisplayAudio, .closeDisplay])

        // Returning to the foreground now reopens the stream and re-enables audio on remote2.
        try await display.resumeFromBackground(on: remote2, timeout: 2.0)
        let waitResumeBarrier = try remote2.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await waitResumeBarrier()
        let afterForeground = server.received.filter { [.openDisplay, .configureDisplayAudio, .closeDisplay].contains($0) }
        XCTAssertEqual(afterForeground, [.openDisplay, .configureDisplayAudio, .closeDisplay, .openDisplay, .configureDisplayAudio])
        display.close()

        // 2. Entering background while initial open() is still awaiting OpenDisplay.Reply must also pause cleanly.
        let vmID2 = UUID()
        let displayInFlight = UTMRemoteAppleDisplay(id: vmID2, name: "VM2", server: remote1)
        defer { displayInFlight.close() }
        let gatedParked = expectation(description: "in-flight openDisplay parked")
        let inFlightClosed = expectation(description: "in-flight pause sent closeDisplay")
        server.armOpenGate()
        server.onGatedOpenParked = { gatedParked.fulfill() }
        server.onClose = { inFlightClosed.fulfill() }

        let opening = Task { @MainActor in
            try await displayInFlight.open(frameRate: 60, bitrate: 0)
        }
        await fulfillment(of: [gatedParked], timeout: 2.0)
        displayInFlight.pauseForBackground()
        server.releaseOpenGate()
        await fulfillment(of: [inFlightClosed], timeout: 2.0)
        try await opening.value

        let remote3 = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        try await displayInFlight.reopen(on: remote3, timeout: 2.0)
        XCTAssertTrue(displayInFlight.server === remote3)
        XCTAssertNil(UTMRemoteAppleDisplay.display(for: vmID2))
    }

    @MainActor
    func testForegroundResumeAcrossAllReconnectPhases() async throws {
        final class RecordingServer: LocalInterface, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var received: [UTMRemoteMessageServer] = []
            var onClose: (() -> Void)?
            var onAudioConfigured: (() -> Void)?

            func clearLog() {
                lock.lock()
                received.removeAll()
                lock.unlock()
            }

            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                lock.lock()
                received.append(message)
                let closeCallback = message == .closeDisplay ? onClose : nil
                if closeCallback != nil {
                    onClose = nil
                }
                let audioCallback = message == .configureDisplayAudio ? onAudioConfigured : nil
                if audioCallback != nil {
                    onAudioConfigured = nil
                }
                lock.unlock()
                closeCallback?()
                audioCallback?()
                switch message {
                case .openDisplay:
                    return try UTMRemoteMessageServer.OpenDisplay.Reply(
                        codec: "avc1",
                        width: 1280,
                        height: 720,
                        canShareClipboard: true
                    ).encode()
                case .listVirtualMachines:
                    return try UTMRemoteMessageServer.ListVirtualMachines.Reply(ids: []).encode()
                case .configureDisplayAudio:
                    return try UTMRemoteMessageServer.ConfigureDisplayAudio.Reply(unavailableReason: nil).encode()
                case .configureDisplay:
                    return try UTMRemoteMessageServer.ConfigureDisplay.Reply(diagnostics: "{}").encode()
                case .closeDisplay:
                    return try UTMRemoteMessageServer.CloseDisplay.Reply().encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }

            func handle(error: Error) {}
        }

        final class StubClientLocal: LocalInterface, @unchecked Sendable {
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data { Data() }
            func handle(error: Error) {}
        }

        let pipe = InMemoryDuplexPipe()
        defer { pipe.close() }
        let server = RecordingServer()
        let serverPeer = UTMRemotePeer(
            incoming: pipe.serverIncoming,
            send: pipe.serverSend,
            close: pipe.close,
            localInterface: server
        )
        let clientPeer = UTMRemotePeer(
            incoming: pipe.clientIncoming,
            send: pipe.clientSend,
            close: pipe.close,
            localInterface: StubClientLocal()
        )
        _ = serverPeer

        let dummyConnection = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        let remote1 = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        let vmID = UUID()
        let data = UTMRemoteData()
        let display = UTMRemoteAppleDisplay(id: vmID, name: "VM", server: remote1)
        defer { display.close() }

        let initialAudio = expectation(description: "initial audio configured")
        server.onAudioConfigured = { initialAudio.fulfill() }
        try await display.open(frameRate: 60, bitrate: 0)
        display.setAudioEnabled(true)
        await fulfillment(of: [initialAudio], timeout: 2.0)

        func filteredLog() -> [UTMRemoteMessageServer] {
            server.received.filter { [.openDisplay, .configureDisplayAudio, .closeDisplay].contains($0) }
        }

        // Phase A: Foreground arrives BEFORE connection replacement (`reopenAppleDisplays`).
        server.clearLog()
        let closeA = expectation(description: "background close A")
        server.onClose = { closeA.fulfill() }
        data.handleDidEnterBackground(displays: [display])
        await fulfillment(of: [closeA], timeout: 2.0)
        XCTAssertNil(UTMRemoteAppleDisplay.display(for: vmID))

        let remote2 = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        data.handleDidBecomeActive(displays: [display], isReconnecting: true, currentServer: { remote2 })
        await data.reopenAppleDisplays(on: remote2, displays: [display])
        await data.completeDeferredForegroundResumeIfNeeded(on: remote2, displays: [display], isCurrentServer: true)
        let barrierA = try remote2.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await barrierA()
        XCTAssertTrue(UTMRemoteAppleDisplay.display(for: vmID) === display)
        XCTAssertEqual(filteredLog(), [.closeDisplay, .openDisplay, .configureDisplayAudio])

        // Phase B: Foreground arrives AFTER connection replacement in background, DURING `listRefreshFromRemote()`.
        server.clearLog()
        let closeB = expectation(description: "background close B")
        server.onClose = { closeB.fulfill() }
        data.handleDidEnterBackground(displays: [display])
        await fulfillment(of: [closeB], timeout: 2.0)

        let remote3 = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        await data.reopenAppleDisplays(on: remote3, displays: [display])
        XCTAssertTrue(display.server === remote3)
        XCTAssertNil(UTMRemoteAppleDisplay.display(for: vmID))

        // App becomes active while `reconnectTask` is still refreshing the VM list.
        data.handleDidBecomeActive(displays: [display], isReconnecting: true, currentServer: { remote3 })
        XCTAssertEqual(display.recovery, .reconnecting)
        await data.completeDeferredForegroundResumeIfNeeded(on: remote3, displays: [display], isCurrentServer: true)
        let barrierB = try remote3.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await barrierB()
        XCTAssertTrue(UTMRemoteAppleDisplay.display(for: vmID) === display)
        XCTAssertEqual(display.recovery, .resuming)
        XCTAssertEqual(filteredLog(), [.closeDisplay, .openDisplay, .configureDisplayAudio])

        // Calling resumeFromBackground explicitly afterwards is idempotent (no duplicate OpenDisplay).
        try await display.resumeFromBackground(on: remote3, timeout: 2.0)
        let barrierB2 = try remote3.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await barrierB2()
        XCTAssertEqual(filteredLog(), [.closeDisplay, .openDisplay, .configureDisplayAudio])

        // Phase C: Foreground arrives during list refresh, then app re-enters background before refresh completes.
        server.clearLog()
        let closeC = expectation(description: "background close C")
        server.onClose = { closeC.fulfill() }
        data.handleDidEnterBackground(displays: [display])
        await fulfillment(of: [closeC], timeout: 2.0)

        let remote4 = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        await data.reopenAppleDisplays(on: remote4, displays: [display])
        data.handleDidBecomeActive(displays: [display], isReconnecting: true, currentServer: { remote4 })
        data.handleDidEnterBackground(displays: [display])
        await data.completeDeferredForegroundResumeIfNeeded(on: remote4, displays: [display], isCurrentServer: true)
        let barrierC = try remote4.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await barrierC()
        XCTAssertNil(UTMRemoteAppleDisplay.display(for: vmID))
        XCTAssertEqual(filteredLog(), [.closeDisplay])

        // Phase D: Foreground arrives AFTER reconnect and list refresh have completely finished.
        let resumedAudioD = expectation(description: "resumed audio D")
        server.onAudioConfigured = { resumedAudioD.fulfill() }
        data.handleDidBecomeActive(displays: [display], isReconnecting: false, currentServer: { remote4 })
        await fulfillment(of: [resumedAudioD], timeout: 2.0)
        XCTAssertTrue(UTMRemoteAppleDisplay.display(for: vmID) === display)
        XCTAssertEqual(filteredLog(), [.closeDisplay, .openDisplay, .configureDisplayAudio])
    }

    @MainActor
    func testStaleDisplayDidCloseAndInFlightClosePreserveNewDisplayStream() async throws {
        final class GatedOpenServer: LocalInterface, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var received: [UTMRemoteMessageServer] = []
            private var openCount = 0
            private var isFirstOpenReleased = false
            private var firstOpenGate: CheckedContinuation<Void, Never>?
            var onFirstOpenEntered: (() -> Void)?

            func releaseFirstOpen() {
                lock.lock()
                isFirstOpenReleased = true
                let gate = firstOpenGate
                firstOpenGate = nil
                lock.unlock()
                gate?.resume()
            }

            func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data {
                lock.lock()
                received.append(message)
                var waitFirst = false
                if message == .openDisplay {
                    openCount += 1
                    waitFirst = (openCount == 1)
                }
                lock.unlock()
                if waitFirst {
                    await withCheckedContinuation { continuation in
                        lock.lock()
                        if isFirstOpenReleased {
                            lock.unlock()
                            continuation.resume()
                            return
                        }
                        firstOpenGate = continuation
                        let entered = onFirstOpenEntered
                        onFirstOpenEntered = nil
                        lock.unlock()
                        entered?()
                    }
                }
                switch message {
                case .openDisplay:
                    return try UTMRemoteMessageServer.OpenDisplay.Reply(
                        codec: "avc1",
                        width: 1280,
                        height: 720,
                        canShareClipboard: true
                    ).encode()
                case .closeDisplay:
                    return try UTMRemoteMessageServer.CloseDisplay.Reply().encode()
                case .configureDisplay:
                    return try UTMRemoteMessageServer.ConfigureDisplay.Reply(diagnostics: "{}").encode()
                case .listVirtualMachines:
                    return try UTMRemoteMessageServer.ListVirtualMachines.Reply(ids: []).encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }

            func handle(error: Error) {}
        }

        final class ForwardingClientLocal: LocalInterface, @unchecked Sendable {
            weak var server: UTMRemoteClient.Remote?
            var onSlowFrameParked: (() -> Void)?
            private var isSlowFrameReleased = false
            private var slowFirstFrameGate: CheckedContinuation<Void, Never>?
            private let lock = NSLock()

            func releaseSlowFrame() {
                lock.lock()
                isSlowFrameReleased = true
                let gate = slowFirstFrameGate
                slowFirstFrameGate = nil
                lock.unlock()
                gate?.resume()
            }

            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data {
                switch message {
                case .displayFrame:
                    let frame = try UTMRemoteMessageClient.DisplayFrame.Request.decode(data)
                    if frame.frameNumber == 999 {
                        await withCheckedContinuation { continuation in
                            lock.lock()
                            if isSlowFrameReleased {
                                lock.unlock()
                                continuation.resume()
                                return
                            }
                            slowFirstFrameGate = continuation
                            let callback = onSlowFrameParked
                            onSlowFrameParked = nil
                            lock.unlock()
                            callback?()
                        }
                    }
                    guard let display = UTMRemoteAppleDisplay.display(for: frame.id),
                          server == nil || display.server === server else {
                        throw UTMRemoteClient.ClientError.displayNotOpen
                    }
                    return Data()
                case .displayDidClose:
                    let req = try UTMRemoteMessageClient.DisplayDidClose.Request.decode(data)
                    let currentServer = server
                    if let display = UTMRemoteAppleDisplay.display(for: req.id),
                       currentServer == nil || display.server === currentServer {
                        display.didClose(reason: req.reason, from: currentServer, orderedSequence: currentServer?.currentOrderedSequence ?? 0)
                    }
                    return try UTMRemoteMessageClient.DisplayDidClose.Reply().encode()
                default:
                    return Data()
                }
            }

            func handle(error: Error) {}
        }

        let pipe = InMemoryDuplexPipe()
        defer { pipe.close() }
        let server = GatedOpenServer()
        let firstOpenArrived = expectation(description: "first openDisplay arrived")
        server.onFirstOpenEntered = { firstOpenArrived.fulfill() }

        let serverPeer = UTMRemotePeer(
            incoming: pipe.serverIncoming,
            send: pipe.serverSend,
            close: pipe.close,
            localInterface: server
        )
        let clientLocal = ForwardingClientLocal()
        let slowFrameParked = expectation(description: "slow frame 999 parked on orderedWorkerTask")
        clientLocal.onSlowFrameParked = { slowFrameParked.fulfill() }
        let clientPeer = UTMRemotePeer(
            incoming: pipe.clientIncoming,
            send: pipe.clientSend,
            close: pipe.close,
            localInterface: clientLocal
        )

        let dummyConnection = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        let remote = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConnection, host: "127.0.0.1")
        clientLocal.server = remote
        let vmID = UUID()

        // 1. Start opening display1, close display1 BEFORE OpenDisplay.Reply #1 returns, and immediately open display2.
        let display1 = UTMRemoteAppleDisplay(id: vmID, name: "VM", server: remote)
        let display2 = UTMRemoteAppleDisplay(id: vmID, name: "VM", server: remote)
        defer {
            display1.close()
            display2.close()
        }
        let open1 = Task { @MainActor in
            try await display1.open(frameRate: 60, bitrate: 0)
        }
        await fulfillment(of: [firstOpenArrived], timeout: 2.0)
        display1.close()

        let open2 = Task { @MainActor in
            try await display2.open(frameRate: 60, bitrate: 0)
        }
        // Drain MainActor's FIFO queue so open2 runs through its synchronous enqueueOpenDisplay call before releasing #1.
        await Task { @MainActor in }.value
        server.releaseFirstOpen()
        try await open1.value
        try await open2.value

        XCTAssertFalse(display1.isOpen)
        XCTAssertTrue(display2.isOpen)
        XCTAssertTrue(UTMRemoteAppleDisplay.display(for: vmID) === display2)
        XCTAssertEqual(Array(server.received.prefix(3)), [.openDisplay, .closeDisplay, .openDisplay])

        // 2. Simulate an old session's DisplayDidClose queued behind a slow ordered frame BEFORE reopen()'s OpenDisplay.Reply.
        let slowFrame = UTMRemoteMessageClient.DisplayFrame.Request(
            id: vmID, frameNumber: 999, captureTime: 1, pointerSequence: 0, isKeyframe: false, parameterSets: [], data: Data([0])
        )
        let slowReply = serverPeer.enqueuePreencoded(id: UTMRemoteMessageClient.DisplayFrame.id.rawValue, data: slowFrame.encode())
        let staleClosePayload = try UTMRemoteMessageClient.DisplayDidClose.Request(id: vmID, reason: "old session closed").encode()
        let staleCloseReply = serverPeer.enqueuePreencoded(id: UTMRemoteMessageClient.DisplayDidClose.id.rawValue, data: staleClosePayload)

        // Wait until orderedWorkerTask is parked on frame 999; serverPeer's FIFO outbound queue guarantees staleClose is
        // already enqueued ahead of any reply to reopen()'s OpenDisplay.
        await fulfillment(of: [slowFrameParked], timeout: 2.0)

        // Reopen display2: OpenDisplay.Reply arrives with rxSequence > staleClose's rxSequence and records its watermark synchronously on readerTask.
        try await display2.reopen(on: remote, timeout: 2.0)
        clientLocal.releaseSlowFrame()
        try await UTMRemoteClient.withDeadline(2.0) {
            _ = try await slowReply.wait()
            _ = try await staleCloseReply.wait()
        }
        await Task { @MainActor in }.value

        // Stale DisplayDidClose must NOT tear down display2!
        XCTAssertTrue(display2.isOpen)
        XCTAssertNil(display2.closedReason)

        // 3. A genuine DisplayDidClose emitted AFTER reopen()'s OpenDisplay.Reply MUST close display2 cleanly.
        let genuineClosePayload = try UTMRemoteMessageClient.DisplayDidClose.Request(id: vmID, reason: "VM stopped after reopen").encode()
        _ = try await UTMRemoteClient.withDeadline(2.0) {
            try await serverPeer.sendWithReply(message: UTMRemoteMessageClient.displayDidClose, data: genuineClosePayload)
        }
        await Task { @MainActor in }.value
        XCTAssertFalse(display2.isOpen)
        XCTAssertEqual(display2.closedReason, "VM stopped after reopen")

        // 4. Server-closed display2 unregistered itself, so subsequent orphan frames fail fast instead of being silently ACKed.
        let orphanFrame = UTMRemoteMessageClient.DisplayFrame.Request(
            id: vmID, frameNumber: 1, captureTime: 2, pointerSequence: 0, isKeyframe: false, parameterSets: [], data: Data([0])
        )
        do {
            _ = try await serverPeer.sendWithReply(message: UTMRemoteMessageClient.displayFrame, data: orphanFrame.encode())
            XCTFail("Expected orphan DisplayFrame to be rejected when no display is open")
        } catch {
            // Expected error response so server immediately stops streaming & releases audio tap.
        }
    }

    @MainActor
    func testOutOfOrderListHasChangedAndReconnectSnapshotPreserveNewestVMList() async throws {
        actor DelayedInfoServer: LocalInterface {
            typealias ID = UTMRemoteMessageServer
            private var held: CheckedContinuation<Void, Never>?
            private var holdNextSingleQuery = true
            private var onHeld: (() -> Void)?
            private let snapshotIDs: [UUID]
            private var namePrefix: String

            init(snapshotIDs: [UUID], namePrefix: String, onHeld: (() -> Void)?) {
                self.snapshotIDs = snapshotIDs
                self.namePrefix = namePrefix
                self.onHeld = onHeld
            }

            func armSingleHold(_ callback: @escaping () -> Void) {
                holdNextSingleQuery = true
                onHeld = callback
            }

            func setNamePrefix(_ prefix: String) {
                namePrefix = prefix
            }

            func releaseHeld() {
                holdNextSingleQuery = false
                held?.resume()
                held = nil
            }

            nonisolated func handle(error: Error) {}

            func handle(message: ID, data: Data) async throws -> Data {
                switch message {
                case .listVirtualMachines:
                    return try ID.ListVirtualMachines.Reply(ids: snapshotIDs).encode()
                case .getVirtualMachineInformation:
                    let req = try ID.GetVirtualMachineInformation.Request.decode(data)
                    let capturedPrefix = namePrefix
                    if req.ids.count == 1 && holdNextSingleQuery {
                        holdNextSingleQuery = false
                        let notify = onHeld
                        onHeld = nil
                        await withCheckedContinuation { continuation in
                            held = continuation
                            notify?()
                        }
                    }
                    let infos = req.ids.map {
                        ID.VirtualMachineInformation(
                            id: $0,
                            name: "\(capturedPrefix)-\($0.uuidString.prefix(4))",
                            path: "/Mock.utm",
                            isShortcut: false,
                            isSuspended: false,
                            isTakeoverAllowed: false,
                            backend: .qemu,
                            state: .started,
                            mountedDrives: [:]
                        )
                    }
                    return try ID.GetVirtualMachineInformation.Reply(informations: infos).encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }
        }

        let vmA = UUID()
        let vmB = UUID()
        let vmC = UUID()
        let data = UTMRemoteData()

        // 1. Two concurrent ListHasChanged messages where the first [vmA] ("Stale") reply returns AFTER
        //    the second [vmA, vmB] ("Fresh") reply: neither list membership nor vmA's updated name may regress.
        let firstListHeld = expectation(description: "first ListHasChanged info held")
        let server1 = DelayedInfoServer(snapshotIDs: [vmA], namePrefix: "Stale", onHeld: { firstListHeld.fulfill() })
        let pipe1 = InMemoryDuplexPipe()
        let serverPeer1 = UTMRemotePeer(incoming: pipe1.serverIncoming, send: pipe1.serverSend, close: pipe1.close, localInterface: server1)
        let local1 = UTMRemoteClient.Local(data: data)
        let clientPeer1 = UTMRemotePeer(incoming: pipe1.clientIncoming, send: pipe1.clientSend, close: pipe1.close, localInterface: local1)
        let dummyConn = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        let remote1 = UTMRemoteClient.Remote(peer: clientPeer1, connection: dummyConn, host: "127.0.0.1")
        await data.remoteClient.setConnectOverrideForTesting { _ in remote1 }
        defer {
            Task { await data.remoteClient.setConnectOverrideForTesting(nil) }
            remote1.close()
            serverPeer1.close()
            pipe1.close()
        }
        try await data.remoteClient.connect(.init())

        typealias ListMsg = UTMRemoteMessageClient.ListHasChanged
        let firstPush = serverPeer1.enqueuePreencoded(id: ListMsg.id.rawValue, data: try ListMsg.Request(ids: [vmA]).encode())
        await fulfillment(of: [firstListHeld], timeout: 2.0)

        await server1.setNamePrefix("Fresh")
        let secondPush = serverPeer1.enqueuePreencoded(id: ListMsg.id.rawValue, data: try ListMsg.Request(ids: [vmA, vmB]).encode())
        _ = try await UTMRemoteClient.withDeadline(2.0) { try await secondPush.wait() }
        XCTAssertEqual(data.virtualMachines.map(\.id), [vmA, vmB])
        XCTAssertTrue(data.virtualMachines.first?.detailsTitleLabel.hasPrefix("Fresh-") == true)

        await server1.releaseHeld()
        _ = try await UTMRemoteClient.withDeadline(2.0) { try await firstPush.wait() }
        XCTAssertEqual(data.virtualMachines.map(\.id), [vmA, vmB], "Late ListHasChanged reply overwrote newer VM list")
        XCTAssertTrue(data.virtualMachines.first?.detailsTitleLabel.hasPrefix("Fresh-") == true, "Late ListHasChanged reply overwrote newer VM name")

        // 2. Real UTMRemoteData.reconnect(to:) where initial listRefreshFromRemote([vmA]) is overtaken by
        //    a newer ListHasChanged([vmA, vmB, vmC]) on the reconnected stream.
        let reconnectHeld = expectation(description: "reconnect getVirtualMachineInformation held")
        let server2 = DelayedInfoServer(snapshotIDs: [vmA], namePrefix: "ReconnectOld", onHeld: { reconnectHeld.fulfill() })
        let pipe2 = InMemoryDuplexPipe()
        let serverPeer2 = UTMRemotePeer(incoming: pipe2.serverIncoming, send: pipe2.serverSend, close: pipe2.close, localInterface: server2)
        let local2 = UTMRemoteClient.Local(data: data)
        let clientPeer2 = UTMRemotePeer(incoming: pipe2.clientIncoming, send: pipe2.clientSend, close: pipe2.close, localInterface: local2)
        let remote2 = UTMRemoteClient.Remote(peer: clientPeer2, connection: dummyConn, host: "127.0.0.1")
        await data.remoteClient.setConnectOverrideForTesting { _ in remote2 }
        defer {
            remote2.close()
            serverPeer2.close()
            pipe2.close()
        }

        let reconnectJob = Task { @MainActor in
            try await data.reconnect(to: .init())
        }
        await fulfillment(of: [reconnectHeld], timeout: 2.0)

        await server2.setNamePrefix("ReconnectFresh")
        let newerDuringReconnect = serverPeer2.enqueuePreencoded(
            id: ListMsg.id.rawValue,
            data: try ListMsg.Request(ids: [vmA, vmB, vmC]).encode()
        )
        _ = try await UTMRemoteClient.withDeadline(2.0) { try await newerDuringReconnect.wait() }
        XCTAssertEqual(data.virtualMachines.map(\.id), [vmA, vmB, vmC])

        await server2.releaseHeld()
        try await reconnectJob.value
        XCTAssertEqual(data.virtualMachines.map(\.id), [vmA, vmB, vmC], "Late reconnect snapshot overwrote newer ListHasChanged")
        XCTAssertTrue(data.virtualMachines.first?.detailsTitleLabel.hasPrefix("ReconnectFresh-") == true)
    }

    @MainActor
    func testAudioStallTimeoutRecoversInForegroundAndStaysStoppedInBackground() async throws {
        final class MockAudioSource: UTMRemoteAudioSource {
            var onPackets: (([Data], Data) -> Void)?
            let sampleRate = 48_000.0
            let channels = 2
            let diagnostics: [String: Any] = [:]
            private(set) var started = 0
            private(set) var stopped = 0

            func start() throws { started += 1 }
            func stop() { stopped += 1 }
        }

        @MainActor
        final class AudioSessionHost: LocalInterface, @unchecked Sendable {
            typealias ID = UTMRemoteMessageServer
            let vmID: UUID
            let source: MockAudioSource
            var peer: UTMRemotePeer<UTMRemoteMessageServer>!
            private(set) var audio: UTMRemoteAudioSession?
            private(set) var audioEnableRequests = 0
            var onAudioRestarted: (() -> Void)?

            init(vmID: UUID, source: MockAudioSource) {
                self.vmID = vmID
                self.source = source
            }

            nonisolated func handle(error: Error) {}

            nonisolated func handle(message: ID, data: Data) async throws -> Data {
                try await Task { @MainActor in
                    switch message {
                    case .openDisplay:
                        return try ID.OpenDisplay.Reply(codec: "avc1", width: 1280, height: 720, canShareClipboard: true).encode()
                    case .closeDisplay:
                        self.audio?.stop()
                        self.audio = nil
                        return try ID.CloseDisplay.Reply().encode()
                    case .configureDisplay:
                        return try ID.ConfigureDisplay.Reply(diagnostics: "{}").encode()
                    case .configureDisplayAudio:
                        let req = try ID.ConfigureDisplayAudio.Request.decode(data)
                        guard req.isEnabled else {
                            self.audio?.stop()
                            self.audio = nil
                            return try ID.ConfigureDisplayAudio.Reply(unavailableReason: nil).encode()
                        }
                        self.audioEnableRequests += 1
                        if let existing = self.audio, !existing.isRunning {
                            self.audio = nil
                        }
                        if self.audio == nil {
                            self.audio = try UTMRemoteAudioSession(vmID: self.vmID, peer: self.peer, source: self.source)
                            if self.audioEnableRequests >= 2 {
                                self.onAudioRestarted?()
                                self.onAudioRestarted = nil
                            }
                        }
                        return try ID.ConfigureDisplayAudio.Reply(unavailableReason: nil).encode()
                    default:
                        throw PeerError.unsupportedMessage(message.rawValue)
                    }
                }.value
            }
        }

        final class GatedClientLocal: LocalInterface, @unchecked Sendable {
            typealias ID = UTMRemoteMessageClient
            private let inner: UTMRemoteClient.Local
            private let lock = NSLock()
            private var holdFirstAudioPacket = true
            private var heldContinuation: CheckedContinuation<Void, Never>?
            var onFirstAudioHeld: (() -> Void)?

            init(inner: UTMRemoteClient.Local) {
                self.inner = inner
            }

            func releaseHeldAudio() {
                lock.lock()
                holdFirstAudioPacket = false
                let cont = heldContinuation
                heldContinuation = nil
                lock.unlock()
                cont?.resume()
            }

            func handle(error: Error) {
                inner.handle(error: error)
            }

            func handle(message: ID, data: Data) async throws -> Data {
                if message == .displayAudio {
                    let shouldHold: Bool = {
                        lock.lock()
                        defer { lock.unlock() }
                        if holdFirstAudioPacket {
                            holdFirstAudioPacket = false
                            return true
                        }
                        return false
                    }()
                    if shouldHold {
                        await withCheckedContinuation { cont in
                            lock.lock()
                            heldContinuation = cont
                            let callback = onFirstAudioHeld
                            onFirstAudioHeld = nil
                            lock.unlock()
                            callback?()
                        }
                    }
                }
                return try await inner.handle(message: message, data: data)
            }
        }

        let vmID = UUID()
        let source = MockAudioSource()
        let host = AudioSessionHost(vmID: vmID, source: source)
        let data = UTMRemoteData()
        let pipe = InMemoryDuplexPipe()
        let serverPeer = UTMRemotePeer(incoming: pipe.serverIncoming, send: pipe.serverSend, close: pipe.close, localInterface: host)
        host.peer = serverPeer

        let dummyConn = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        var remoteRef: UTMRemoteClient.Remote!
        let innerLocal = UTMRemoteClient.Local(data: data)
        let gatedLocal = GatedClientLocal(inner: innerLocal)
        let clientPeer = UTMRemotePeer(incoming: pipe.clientIncoming, send: pipe.clientSend, close: pipe.close, localInterface: gatedLocal)
        remoteRef = UTMRemoteClient.Remote(peer: clientPeer, connection: dummyConn, host: "127.0.0.1")
        defer {
            host.audio?.stop()
            remoteRef.close()
            serverPeer.close()
            pipe.close()
        }

        let display = UTMRemoteAppleDisplay(id: vmID, name: "VM", server: remoteRef)
        defer { display.close() }

        // 1. Open display and enable sound -> initial capture session starts (started == 1).
        try await display.open(frameRate: 60, bitrate: 0)
        display.setAudioEnabled(true)
        let barrier1 = try remoteRef.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await barrier1()
        XCTAssertEqual(source.started, 1)
        XCTAssertEqual(host.audio?.isRunning, true)

        // 2. Delay the client's first DisplayAudio ACK past the 12s audio stall threshold while video remains open.
        let firstAudioHeld = expectation(description: "first audio packet held before ACK")
        gatedLocal.onFirstAudioHeld = { firstAudioHeld.fulfill() }
        source.onPackets?([Data([0x01]), Data([0x02])], Data())
        await fulfillment(of: [firstAudioHeld], timeout: 2.0)

        let stalledAudio = try XCTUnwrap(host.audio)
        stalledAudio.checkStalled(now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 13_000_000_000)
        XCTAssertFalse(stalledAudio.isRunning)
        XCTAssertEqual(source.stopped, 1)

        // 3. Link recovers (< 15s video timeout): delayed ACK drains, empty-packet stall notice reaches
        //    the active foreground display, and client automatically re-requests ConfigureDisplayAudio(true).
        let audioRestarted = expectation(description: "foreground client automatically re-enabled audio after stall")
        host.onAudioRestarted = { audioRestarted.fulfill() }
        gatedLocal.releaseHeldAudio()
        await fulfillment(of: [audioRestarted], timeout: 2.0)

        XCTAssertEqual(source.started, 2)
        XCTAssertEqual(host.audio?.isRunning, true)
        XCTAssertEqual(host.audioEnableRequests, 2)

        // 4. When paused for background, a stall notice MUST NOT re-request audio or re-mute the Mac.
        display.pauseForBackground()
        let barrier2 = try remoteRef.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await barrier2()
        let requestsBeforeBackgroundNotice = host.audioEnableRequests
        display.receiveAudio(
            .init(id: vmID, sequence: 99, sampleRate: 0, channels: 0, magicCookie: Data(), packets: []),
            from: remoteRef
        )
        await Task { @MainActor in }.value
        let barrier3 = try remoteRef.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: 1)
        _ = try await barrier3()
        XCTAssertEqual(host.audioEnableRequests, requestsBeforeBackgroundNotice, "Backgrounded display must not re-enable Mac audio capture")
    }

    @MainActor
    func testLoadedRemoteVMRebindsConnectionAndUpdatesStateWhenPushOvertakesReconnect() async throws {
        typealias S = UTMRemoteMessageServer
        typealias C = UTMRemoteMessageClient

        actor ReconnectVMServer: LocalInterface {
            typealias ID = UTMRemoteMessageServer
            let id: UUID
            let gate: XCTestExpectation?
            private var parked: CheckedContinuation<Void, Never>?
            private var released = false

            init(id: UUID, gate: XCTestExpectation?) {
                self.id = id
                self.gate = gate
            }

            func release() {
                released = true
                parked?.resume()
                parked = nil
            }

            nonisolated func handle(error: Error) {}

            func handle(message: ID, data: Data) async throws -> Data {
                switch message {
                case .listVirtualMachines:
                    return try ID.ListVirtualMachines.Reply(ids: [id]).encode()
                case .getVirtualMachineInformation:
                    let req = try ID.GetVirtualMachineInformation.Request.decode(data)
                    if let gate = gate, req.ids.count == 1 && !released {
                        await withCheckedContinuation { continuation in
                            parked = continuation
                            gate.fulfill()
                        }
                    }
                    let isPush = req.ids.count > 1
                    let infos = req.ids.map { vmID in
                        ID.VirtualMachineInformation(
                            id: vmID,
                            name: isPush ? "Fresh" : "Snapshot",
                            path: "/Mock.utm",
                            isShortcut: false,
                            isSuspended: false,
                            isTakeoverAllowed: true,
                            backend: vmID == id ? .apple : .qemu,
                            state: .started,
                            mountedDrives: ["drive0": "boot.iso"],
                            usesFlClash: true
                        )
                    }
                    return try ID.GetVirtualMachineInformation.Reply(informations: infos).encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }
        }

        for overlap in [false, true] {
            let id = UUID()
            let second = UUID()
            let data = UTMRemoteData()
            let oldPipe = InMemoryDuplexPipe()
            let newPipe = InMemoryDuplexPipe()
            let oldServer = ReconnectVMServer(id: id, gate: nil)
            let oldServerPeer = UTMRemotePeer(incoming: oldPipe.serverIncoming, send: oldPipe.serverSend, close: oldPipe.close, localInterface: oldServer)
            let oldLocal = UTMRemoteClient.Local(data: data)
            let oldClientPeer = UTMRemotePeer(incoming: oldPipe.clientIncoming, send: oldPipe.clientSend, close: oldPipe.close, localInterface: oldLocal)
            let dummyConn = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
            let oldRemote = UTMRemoteClient.Remote(peer: oldClientPeer, connection: dummyConn, host: "127.0.0.1")
            oldLocal.bindServerForTesting(oldRemote)

            let gate = expectation(description: "snapshot details held (overlap=\(overlap))")
            let newServer = ReconnectVMServer(id: id, gate: gate)
            let newServerPeer = UTMRemotePeer(incoming: newPipe.serverIncoming, send: newPipe.serverSend, close: newPipe.close, localInterface: newServer)
            let newLocal = UTMRemoteClient.Local(data: data)
            let newClientPeer = UTMRemotePeer(incoming: newPipe.clientIncoming, send: newPipe.clientSend, close: newPipe.close, localInterface: newLocal)
            let newRemote = UTMRemoteClient.Remote(peer: newClientPeer, connection: dummyConn, host: "127.0.0.1")
            newLocal.bindServerForTesting(newRemote)
            defer {
                Task { await data.remoteClient.setConnectOverrideForTesting(nil) }
                oldRemote.close()
                oldServerPeer.close()
                newRemote.close()
                newServerPeer.close()
                oldPipe.close()
                newPipe.close()
            }

            await data.remoteClient.setConnectOverrideForTesting { _ in oldRemote }
            try await data.remoteClient.connect(.init())

            let initialItem = S.VirtualMachineInformation(
                id: id,
                name: "Initial",
                path: "/Mock.utm",
                isShortcut: false,
                isSuspended: true,
                isTakeoverAllowed: false,
                backend: .apple,
                state: .paused,
                mountedDrives: [:],
                usesFlClash: false
            )
            let vm = VMRemoteData(fromRemoteItem: initialItem)
            let config = UTMAppleConfiguration()
            config.information.name = "Initial"
            let wrapped = UTMRemoteStreamedVirtualMachine(
                forRemoteServer: oldRemote,
                remotePath: initialItem.path,
                isShortcut: false,
                entry: try XCTUnwrap(vm.registryEntry),
                config: config
            )
            await wrapped.updateRemoteState(.paused)
            vm.installWrappedForTesting(wrapped)
            data.seedVirtualMachinesForTesting([vm])
            XCTAssertTrue(vm.isLoaded)
            XCTAssertEqual(vm.remoteState, .paused)

            await data.remoteClient.setConnectOverrideForTesting { _ in newRemote }
            let reconnectTask = Task { @MainActor in
                try await data.reconnect(to: .init())
            }
            await fulfillment(of: [gate], timeout: 2.0)
            XCTAssertTrue(oldRemote.isClosed)

            if overlap {
                let push = newServerPeer.enqueuePreencoded(
                    id: C.ListHasChanged.id.rawValue,
                    data: try C.ListHasChanged.Request(ids: [id, second]).encode()
                )
                _ = try await UTMRemoteClient.withDeadline(2.0) { try await push.wait() }
                XCTAssertEqual(data.virtualMachines.map(\.id), [id, second])
            }

            await newServer.release()
            try await reconnectTask.value
            await Task { @MainActor in }.value

            let currentIDs = try await newRemote.listVirtualMachines()
            XCTAssertEqual(currentIDs, [id])
            let viaRetainedVM = try? await wrapped.server.listVirtualMachines()
            XCTAssertTrue(data.virtualMachines.first === vm, "overlap=\(overlap) lost VMRemoteData identity")
            XCTAssertTrue(wrapped.server === newRemote, "overlap=\(overlap) retained VM kept closed server")
            XCTAssertEqual(viaRetainedVM, [id], "overlap=\(overlap) RPC via retained VM failed")
            XCTAssertEqual(vm.remoteState, .started)
            XCTAssertEqual(wrapped.state, .started)
            XCTAssertTrue(vm.isTakeoverAllowed)
            XCTAssertTrue(vm.usesFlClash)
            if overlap {
                XCTAssertEqual(data.virtualMachines.map(\.id), [id, second])
                XCTAssertEqual(vm.detailsTitleLabel, "Fresh")
            } else {
                XCTAssertEqual(data.virtualMachines.map(\.id), [id])
                XCTAssertEqual(vm.detailsTitleLabel, "Snapshot")
            }
        }
    }

    @MainActor
    func testEndToEndReconnectDefersAndCompletesForegroundDisplayResumeDuringListRefresh() async throws {
        actor GateServer: LocalInterface {
            typealias ID = UTMRemoteMessageServer
            private var events: [ID] = []
            private var pending: CheckedContinuation<Void, Never>?
            private let gate: XCTestExpectation?
            private var released = false

            init(gate: XCTestExpectation?) {
                self.gate = gate
            }

            func release() {
                released = true
                pending?.resume()
                pending = nil
            }

            func snapshot() -> [ID] {
                events
            }

            nonisolated func handle(error: Error) {}

            func handle(message: ID, data: Data) async throws -> Data {
                switch message {
                case .listVirtualMachines:
                    return try ID.ListVirtualMachines.Reply(ids: []).encode()
                case .getVirtualMachineInformation:
                    if let gate = gate, !released {
                        await withCheckedContinuation { continuation in
                            pending = continuation
                            gate.fulfill()
                        }
                    }
                    return try ID.GetVirtualMachineInformation.Reply(informations: []).encode()
                case .openDisplay:
                    events.append(message)
                    return try ID.OpenDisplay.Reply(codec: "avc1", width: 1280, height: 720, canShareClipboard: true).encode()
                case .closeDisplay:
                    events.append(message)
                    return try ID.CloseDisplay.Reply().encode()
                case .configureDisplayAudio:
                    let req = try ID.ConfigureDisplayAudio.Request.decode(data)
                    if req.isEnabled {
                        events.append(message)
                    }
                    return try ID.ConfigureDisplayAudio.Reply(unavailableReason: nil).encode()
                case .configureDisplay:
                    return try ID.ConfigureDisplay.Reply(diagnostics: "{}").encode()
                default:
                    throw PeerError.unsupportedMessage(message.rawValue)
                }
            }
        }

        final class EmptyClientLocal: LocalInterface {
            func handle(message: UTMRemoteMessageClient, data: Data) async throws -> Data { Data() }
            func handle(error: Error) {}
        }

        let dummyConn = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        let listGate = expectation(description: "reconnect list refresh held at getVirtualMachineInformation")
        let serverA = GateServer(gate: nil)
        let serverB = GateServer(gate: listGate)
        let pipeA = InMemoryDuplexPipe()
        let pipeB = InMemoryDuplexPipe()
        let serverPeerA = UTMRemotePeer(incoming: pipeA.serverIncoming, send: pipeA.serverSend, close: pipeA.close, localInterface: serverA)
        let clientPeerA = UTMRemotePeer(incoming: pipeA.clientIncoming, send: pipeA.clientSend, close: pipeA.close, localInterface: EmptyClientLocal())
        let remoteA = UTMRemoteClient.Remote(peer: clientPeerA, connection: dummyConn, host: "127.0.0.1")

        let serverPeerB = UTMRemotePeer(incoming: pipeB.serverIncoming, send: pipeB.serverSend, close: pipeB.close, localInterface: serverB)
        let clientPeerB = UTMRemotePeer(incoming: pipeB.clientIncoming, send: pipeB.clientSend, close: pipeB.close, localInterface: EmptyClientLocal())
        let remoteB = UTMRemoteClient.Remote(peer: clientPeerB, connection: dummyConn, host: "127.0.0.1")

        let vmID = UUID()
        let data = UTMRemoteData()
        let display = UTMRemoteAppleDisplay(id: vmID, name: "Probe", server: remoteA)
        data.appleDisplaysOverrideForTesting = [display]
        defer {
            display.close()
            data.appleDisplaysOverrideForTesting = nil
            Task { await data.remoteClient.setConnectOverrideForTesting(nil) }
            remoteA.close()
            remoteB.close()
            serverPeerA.close()
            serverPeerB.close()
            pipeA.close()
            pipeB.close()
        }

        func barrier(_ remote: UTMRemoteClient.Remote) async throws {
            let waiter = try remote.enqueueConfigureDisplay(id: vmID, isKeyframeRequested: false, bitrate: nil)
            _ = try await UTMRemoteClient.withDeadline(2.0) { try await waiter() }
        }

        try await display.open(frameRate: 60, bitrate: 0)
        display.setAudioEnabled(true)
        data.handleDidEnterBackground()
        try await barrier(remoteA)

        await data.remoteClient.setConnectOverrideForTesting { _ in remoteB }
        let reconnectJob = Task { @MainActor in
            try await data.reconnect(to: .init())
        }
        await fulfillment(of: [listGate], timeout: 3.0)
        XCTAssertTrue(display.server === remoteB)
        XCTAssertNil(UTMRemoteAppleDisplay.display(for: vmID))

        data.handleDidBecomeActive()
        XCTAssertEqual(display.recovery, .reconnecting)
        try await barrier(remoteB)
        let beforeRelease = await serverB.snapshot()
        XCTAssertTrue(beforeRelease.isEmpty)

        await serverB.release()
        try await reconnectJob.value
        try await barrier(remoteB)

        let afterRelease = await serverB.snapshot()
        XCTAssertTrue(UTMRemoteAppleDisplay.display(for: vmID) === display)
        XCTAssertEqual(afterRelease, [.openDisplay, .configureDisplayAudio])
        XCTAssertEqual(display.recovery, .resuming)

        // Repeated foreground activation is idempotent.
        data.handleDidBecomeActive()
        try await barrier(remoteB)
        let afterRepeat = await serverB.snapshot()
        XCTAssertEqual(afterRepeat, afterRelease)
    }

    @MainActor
    func testAudioStallNoticesAndDiscardedEnqueuedRepliesReclaimPeerSlots() async throws {
        final class MockSource: UTMRemoteAudioSource {
            var onPackets: (([Data], Data) -> Void)?
            let sampleRate = 48_000.0
            let channels = 2
            var diagnostics: [String: Any] { [:] }
            func start() throws {}
            func stop() {}
        }

        actorAudioSink: do {
            actor AudioSink: LocalInterface {
                typealias ID = UTMRemoteMessageClient
                private var held: CheckedContinuation<Void, Never>?
                private var gate: XCTestExpectation?
                private(set) var notices = 0

                func arm(_ expectation: XCTestExpectation) {
                    gate = expectation
                }

                func release() {
                    held?.resume()
                    held = nil
                }

                nonisolated func handle(error: Error) {}

                func handle(message: ID, data: Data) async throws -> Data {
                    if message == .displayAudio {
                        let req = try ID.DisplayAudio.Request.decode(data)
                        if req.packets.isEmpty {
                            notices += 1
                        } else if let currentGate = gate {
                            gate = nil
                            await withCheckedContinuation { continuation in
                                held = continuation
                                currentGate.fulfill()
                            }
                        }
                    }
                    return Data()
                }
            }

            final class EmptyHost: LocalInterface {
                func handle(message: UTMRemoteMessageServer, data: Data) async throws -> Data { Data() }
                func handle(error: Error) {}
            }

            let pipe = InMemoryDuplexPipe()
            let sink = AudioSink()
            let serverPeer = UTMRemotePeer(incoming: pipe.serverIncoming, send: pipe.serverSend, close: pipe.close, localInterface: EmptyHost())
            let clientPeer = UTMRemotePeer(incoming: pipe.clientIncoming, send: pipe.clientSend, close: pipe.close, localInterface: sink)
            defer {
                serverPeer.close()
                clientPeer.close()
                pipe.close()
            }

            let vmID = UUID()
            XCTAssertEqual(serverPeer.trackedSlotCountForTesting, 0)

            for _ in 0..<5 {
                let gate = expectation(description: "hold audio ACK")
                await sink.arm(gate)
                let source = MockSource()
                let session = try UTMRemoteAudioSession(vmID: vmID, peer: serverPeer, source: source)
                source.onPackets?([Data([1]), Data([2])], Data())
                await fulfillment(of: [gate], timeout: 2.0)

                session.checkStalled(now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 13_000_000_000)
                XCTAssertFalse(session.isRunning)

                await sink.release()
                _ = try await UTMRemoteClient.withDeadline(2.0) {
                    try await serverPeer.sendWithReply(message: UTMRemoteMessageClient.displayFrame, data: Data())
                }
                let deadline = Date().addingTimeInterval(2.0)
                while session.diagnostics["unacknowledged"] as? Int != 0 && Date() < deadline {
                    await Task.yield()
                }
                XCTAssertEqual(session.diagnostics["unacknowledged"] as? Int, 0)
                XCTAssertEqual(serverPeer.trackedSlotCountForTesting, 0, "Audio stall notice leaked a reply slot in UTMRemotePeer")
            }
            let totalNotices = await sink.notices
            XCTAssertEqual(totalNotices, 5)

            // Even if a caller uses enqueuePreencoded and discards EnqueuedReply without awaiting it,
            // EnqueuedReply.deinit cancels the unconsumed slot so completed responses never accumulate.
            _ = serverPeer.enqueuePreencoded(id: UTMRemoteMessageClient.displayFrame.rawValue, data: Data())
            _ = try await UTMRemoteClient.withDeadline(2.0) {
                try await serverPeer.sendWithReply(message: UTMRemoteMessageClient.displayFrame, data: Data())
            }
            XCTAssertEqual(serverPeer.trackedSlotCountForTesting, 0, "Discarded EnqueuedReply leaked a slot in UTMRemotePeer")
        }
    }
}

private final class InMemoryDuplexPipe: @unchecked Sendable {
    let serverIncoming: AsyncThrowingStream<Data, Error>
    let clientIncoming: AsyncThrowingStream<Data, Error>
    let serverSend: @Sendable (Data) async throws -> Void
    let clientSend: @Sendable (Data) async throws -> Void
    let close: @Sendable () -> Void

    init() {
        let (sStream, sCont) = AsyncThrowingStream<Data, Error>.makeStream()
        let (cStream, cCont) = AsyncThrowingStream<Data, Error>.makeStream()
        self.serverIncoming = sStream
        self.clientIncoming = cStream
        self.serverSend = { cCont.yield($0) }
        self.clientSend = { sCont.yield($0) }
        self.close = {
            sCont.finish()
            cCont.finish()
        }
    }
}
#endif
