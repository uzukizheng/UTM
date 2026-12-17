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
