//
// Copyright © 2024 osy. All rights reserved.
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

import Foundation
import SwiftConnect

protocol UTMRemoteOrderedMessageID: MessageID, Sendable {
    /// Whether incoming requests of this kind must be handled in arrival order on the stream lane
    /// rather than concurrently with slow control RPCs.
    var isOrderedStreamMessage: Bool { get }
}

enum UTMRemoteMessageServer: UInt8, UTMRemoteOrderedMessageID {
    static let version = 1
    case serverHandshake
    case listVirtualMachines
    case reorderVirtualMachines
    case getVirtualMachineInformation
    case getQEMUConfiguration
    case getPackageSize
    case getPackageFile
    case sendPackageFile
    case deletePackageFile
    case mountGuestToolsOnVirtualMachine
    case startVirtualMachine
    case stopVirtualMachine
    case restartVirtualMachine
    case pauseVirtualMachine
    case resumeVirtualMachine
    case saveSnapshotVirtualMachine
    case deleteSnapshotVirtualMachine
    case restoreSnapshotVirtualMachine
    case changePointerTypeVirtualMachine
    case openDisplay
    case closeDisplay
    case sendDisplayPointer
    case sendDisplayScroll
    case sendDisplayKey
    case sendDisplayText
    case configureDisplay
    case configureDisplayAudio
    case pasteDisplayClipboard
    case copyDisplayClipboard
    case sendDisplayKeys
    case flClashControl

    var isOrderedStreamMessage: Bool {
        switch self {
        case .openDisplay, .closeDisplay, .configureDisplay, .configureDisplayAudio,
             .sendDisplayPointer, .sendDisplayScroll, .sendDisplayKey, .sendDisplayText,
             .pasteDisplayClipboard, .copyDisplayClipboard, .sendDisplayKeys:
            return true
        default:
            return false
        }
    }
}


enum UTMRemoteMessageClient: UInt8, UTMRemoteOrderedMessageID {
    static let version = 1
    case clientHandshake
    case listHasChanged
    case qemuConfigurationHasChanged
    case mountedDrivesHasChanged
    case virtualMachineDidTransition
    case virtualMachineDidError
    case displayFrame
    case displayDidChangeFormat
    case displayDidClose
    case displayAudio
    case displayClipboardDidCopy

    var isOrderedStreamMessage: Bool {
        switch self {
        case .mountedDrivesHasChanged, .virtualMachineDidTransition,
             .displayFrame, .displayDidChangeFormat, .displayDidClose, .displayAudio:
            return true
        case .clientHandshake, .listHasChanged, .qemuConfigurationHasChanged,
             .virtualMachineDidError, .displayClipboardDidCopy:
            return false
        }
    }
}

extension UTMRemoteMessageServer {
    struct ServerHandshake: Message {
        static let id = UTMRemoteMessageServer.serverHandshake

        struct Request: Serializable, Codable {
            let version: Int
            let password: String?
        }

        struct Reply: Serializable, Codable {
            let version: Int
            let isAuthenticated: Bool
            let capabilities: UTMCapabilities
            let model: String
        }
    }

    struct VirtualMachineInformation: Serializable, Codable {
        let id: UUID
        let name: String
        let path: String
        let isShortcut: Bool
        let isSuspended: Bool
        let isTakeoverAllowed: Bool
        let backend: UTMBackend
        let state: UTMVirtualMachineState
        let mountedDrives: [String: String]
        var usesFlClash: Bool? = nil
    }

    struct ListVirtualMachines: Message {
        static let id = UTMRemoteMessageServer.listVirtualMachines

        struct Request: Serializable, Codable {}

        struct Reply: Serializable, Codable {
            let ids: [UUID]
        }
    }

    struct ReorderVirtualMachines: Message {
        static let id = UTMRemoteMessageServer.reorderVirtualMachines

        struct Request: Serializable, Codable {
            let ids: [UUID]
            let offset: Int
        }

        struct Reply: Serializable, Codable {}
    }

    struct GetVirtualMachineInformation: Message {
        static let id = UTMRemoteMessageServer.getVirtualMachineInformation

        struct Request: Serializable, Codable {
            let ids: [UUID]
        }

        struct Reply: Serializable, Codable {
            let informations: [VirtualMachineInformation]
        }
    }

    struct GetQEMUConfiguration: Message {
        static let id = UTMRemoteMessageServer.getQEMUConfiguration

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {
            let configuration: UTMQemuConfiguration
        }
    }

    struct GetPackageSize: Message {
        static let id = UTMRemoteMessageServer.getPackageSize

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {
            let size: Int64
        }
    }

    struct GetPackageFile: Message {
        static let id = UTMRemoteMessageServer.getPackageFile

        struct Request: Serializable, Codable {
            let id: UUID
            let relativePathComponents: [String]
            let lastModified: Date?
        }

        struct Reply: Serializable, Codable {
            let data: Data?
            let lastModified: Date
        }
    }

    struct SendPackageFile: Message {
        static let id = UTMRemoteMessageServer.sendPackageFile

        struct Request: Serializable, Codable {
            let id: UUID
            let relativePathComponents: [String]
            let lastModified: Date
            let data: Data
        }

        struct Reply: Serializable, Codable {}
    }

    struct DeletePackageFile: Message {
        static let id = UTMRemoteMessageServer.deletePackageFile

        struct Request: Serializable, Codable {
            let id: UUID
            let relativePathComponents: [String]
        }

        struct Reply: Serializable, Codable {}
    }

    struct MountGuestToolsOnVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.mountGuestToolsOnVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {}
    }

    struct StartVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.startVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
            let options: UTMVirtualMachineStartOptions
        }

        struct ServerInformation: Serializable, Codable {
            let spicePortInternal: UInt16
            let spicePortExternal: UInt16?
            let spiceHostExternal: String?
            let spicePublicKey: Data
            let spicePassword: String
        }

        struct Reply: Serializable, Codable {
            let serverInfo: ServerInformation
        }
    }

    struct StopVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.stopVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
            let method: UTMVirtualMachineStopMethod
        }

        struct Reply: Serializable, Codable {}
    }

    struct RestartVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.restartVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {}
    }

    struct PauseVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.pauseVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {}
    }

    struct ResumeVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.resumeVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {}
    }

    struct SaveSnapshotVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.saveSnapshotVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
            let name: String?
        }

        struct Reply: Serializable, Codable {}
    }

    struct DeleteSnapshotVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.deleteSnapshotVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
            let name: String?
        }

        struct Reply: Serializable, Codable {}
    }

    struct RestoreSnapshotVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.restoreSnapshotVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
            let name: String?
        }

        struct Reply: Serializable, Codable {}
    }

    struct ChangePointerTypeVirtualMachine: Message {
        static let id = UTMRemoteMessageServer.changePointerTypeVirtualMachine

        struct Request: Serializable, Codable {
            let id: UUID
            let isTabletMode: Bool
        }

        struct Reply: Serializable, Codable {}
    }

    /// Authenticated VM controls. Only display metadata crosses the wire.
    struct FlClashControl: Message {
        static let id = UTMRemoteMessageServer.flClashControl
        enum Action: Codable {
            case groups
            case select(group: String, node: String, reconnect: Bool)
            case delay(group: String, node: String)
            case connections
            case disconnect(UInt64)
            case profiles
            case use(UUID)
            case reload
            case update(UUID)
        }

        struct Request: Serializable, Codable {
            let id: UUID
            let action: Action
        }

        struct Profile: Codable, Identifiable {
            let id: UUID
            let name: String
            let active: Bool
            let canUpdate: Bool
        }

        struct Reply: Serializable, Codable {
            var groups: [UTMFlClashGroup]?
            var delay: Int?
            var profiles: [Profile]?
            var connections: UTMFlClashConnections?
        }
    }

    // MARK: - Displays of Apple virtual machines

    /// Starts streaming the display of a running Apple virtual machine to this client, as
    /// `DisplayFrame` messages. The display's window must be open on the server.
    struct OpenDisplay: Message {
        static let id = UTMRemoteMessageServer.openDisplay

        struct Request: Serializable, Codable {
            let id: UUID
            /// Codecs the client can decode, the one it prefers first: "hevc", "h264".
            let codecs: [String]
            /// Largest frame the client wants, in pixels; 0 for no limit.
            let maxWidth: Int
            let maxHeight: Int
            /// Most frames a second the client wants.
            let frameRate: Int
            /// Target bitrate in bits a second; 0 or nil lets the Mac adapt it to the link.
            var bitrate: Int? = nil
        }

        struct Reply: Serializable, Codable {
            let codec: String
            let width: Int
            let height: Int
            /// Whether text can be copied and pasted through the Mac's clipboard, as a macOS guest with clipboard
            /// sharing on allows; nil from a Mac that cannot.
            let canShareClipboard: Bool?
            /// Whether this virtual machine is running in FlClash network mode; nil from an older server.
            var usesFlClash: Bool? = nil
        }
    }

    struct CloseDisplay: Message {
        static let id = UTMRemoteMessageServer.closeDisplay

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {}
    }

    /// Moves the pointer, pressing or releasing buttons on the way.
    struct SendDisplayPointer: Message {
        static let id = UTMRemoteMessageServer.sendDisplayPointer

        struct Request: Serializable, Codable {
            let id: UUID
            /// Grows with every pointer message; each frame names the last one applied before it.
            let sequence: UInt32
            /// Position in the frame, from 0 to 1, from the top left.
            let x: Double
            let y: Double
            /// Buttons held: bit 0 left, bit 1 right, bit 2 middle.
            let buttons: Int
        }

        struct Reply: Serializable, Codable {}
    }

    struct SendDisplayScroll: Message {
        static let id = UTMRemoteMessageServer.sendDisplayScroll

        struct Request: Serializable, Codable {
            let id: UUID
            /// How far the wheel turns: positive y up, positive x left, like a scroll wheel event.
            let deltaX: Double
            let deltaY: Double
            /// Whether the deltas are lines (a mouse wheel) rather than pixels (a trackpad).
            let isLines: Bool
        }

        struct Reply: Serializable, Codable {}
    }

    struct SendDisplayKey: Message {
        static let id = UTMRemoteMessageServer.sendDisplayKey

        struct Request: Serializable, Codable {
            let id: UUID
            /// PC scan code: set 1 make code, 0xE0xx for an extended key, as UTM's keyboards send.
            let scanCode: Int
            let isDown: Bool
        }

        struct Reply: Serializable, Codable {}
    }

    /// Types text as key presses on a US keyboard layout.
    struct SendDisplayText: Message {
        static let id = UTMRemoteMessageServer.sendDisplayText

        struct Request: Serializable, Codable {
            let id: UUID
            let text: String
        }

        struct Reply: Serializable, Codable {}
    }

    /// Changes how a display is streamed, and describes the stream.
    struct ConfigureDisplay: Message {
        static let id = UTMRemoteMessageServer.configureDisplay

        struct Request: Serializable, Codable {
            let id: UUID
            /// Asks for a keyframe, as a decoder that lost track does.
            let isKeyframeRequested: Bool
            /// Where frames come from: "automatic", "surface" or "redraw"; nil to keep it.
            let source: String?
            /// Target bitrate in bits a second; nil to keep adapting it.
            let bitrate: Int?
        }

        struct Reply: Serializable, Codable {
            /// JSON: the frame source and the stream's statistics.
            let diagnostics: String
        }
    }

    /// Turns the sound of an open display on or off. A display starts without sound, so a client
    /// that never asks for it never gets a message it does not know.
    struct ConfigureDisplayAudio: Message {
        static let id = UTMRemoteMessageServer.configureDisplayAudio

        struct Request: Serializable, Codable {
            let id: UUID
            let isEnabled: Bool
        }

        struct Reply: Serializable, Codable {
            /// Why there is no sound, such as the Mac not letting UTM record it; nil when it plays.
            let unavailableReason: String?
        }
    }

    /// Puts text on the Mac's clipboard, which the virtual machine's clipboard sharing passes to the
    /// guest, and presses Command-V there. The Mac answers at once and pastes in the background, after
    /// the keys before it.
    struct PasteDisplayClipboard: Message {
        static let id = UTMRemoteMessageServer.pasteDisplayClipboard

        struct Request: Serializable, Codable {
            let id: UUID
            /// The text to put on the clipboard; nil to paste what the guest has.
            let text: String?
            /// Whether Command-V is pressed: without it, the text only waits on the clipboard.
            let pastes: Bool
        }

        struct Reply: Serializable, Codable {
            /// Why nothing is pasted, such as clipboard sharing being off; nil when it is.
            let unavailableReason: String?
        }
    }

    /// Presses Command-C in the guest. The Mac answers at once: the copied text follows in
    /// `DisplayClipboardDidCopy`, as the guest takes a moment to put it on the Mac's clipboard.
    struct CopyDisplayClipboard: Message {
        static let id = UTMRemoteMessageServer.copyDisplayClipboard

        struct Request: Serializable, Codable {
            let id: UUID
        }

        struct Reply: Serializable, Codable {
            /// Why nothing is copied, such as clipboard sharing being off; nil when the keys are pressed.
            let unavailableReason: String?
        }
    }

    /// Presses and releases keys in order, close together, so that how long a key is down in the virtual machine
    /// does not depend on the network: a tap is sent as its press and release at once. Only a Mac whose capabilities
    /// include `hasDisplayKeySequences` takes it.
    struct SendDisplayKeys: Message {
        static let id = UTMRemoteMessageServer.sendDisplayKeys

        struct Request: Serializable, Codable {
            let id: UUID
            /// PC scan codes, as in `SendDisplayKey`.
            let scanCodes: [Int]
            /// Whether each key in `scanCodes` goes down.
            let isDown: [Bool]
        }

        struct Reply: Serializable, Codable {}
    }
}

extension Serializable where Self == UTMRemoteMessageServer.GetQEMUConfiguration.Reply {
    static func decode(_ data: Data) throws -> Self {
        let decoder = Decoder()
        decoder.userInfo[.dataURL] = URL(fileURLWithPath: "/")
        return try decoder.decode(Self.self, from: data)
    }
}

extension Serializable where Self == UTMRemoteMessageClient.QEMUConfigurationHasChanged.Request {
    static func decode(_ data: Data) throws -> Self {
        let decoder = Decoder()
        decoder.userInfo[.dataURL] = URL(fileURLWithPath: "/")
        return try decoder.decode(Self.self, from: data)
    }
}

extension UTMRemoteMessageClient {
    struct ClientHandshake: Message {
        static let id = UTMRemoteMessageClient.clientHandshake

        struct Request: Serializable, Codable {
            let version: Int
        }

        struct Reply: Serializable, Codable {
            let version: Int
            let capabilities: UTMCapabilities
        }
    }

    struct ListHasChanged: Message {
        static let id = UTMRemoteMessageClient.listHasChanged

        struct Request: Serializable, Codable {
            let ids: [UUID]
        }

        struct Reply: Serializable, Codable {}
    }

    struct QEMUConfigurationHasChanged: Message {
        static let id = UTMRemoteMessageClient.qemuConfigurationHasChanged

        struct Request: Serializable, Codable {
            let id: UUID
            let configuration: UTMQemuConfiguration
        }

        struct Reply: Serializable, Codable {}
    }

    struct MountedDrivesHasChanged: Message {
        static let id = UTMRemoteMessageClient.mountedDrivesHasChanged

        struct Request: Serializable, Codable {
            let id: UUID
            let mountedDrives: [String: String]
        }

        struct Reply: Serializable, Codable {}
    }

    struct VirtualMachineDidTransition: Message {
        static let id = UTMRemoteMessageClient.virtualMachineDidTransition

        struct Request: Serializable, Codable {
            let id: UUID
            let state: UTMVirtualMachineState
            let isTakeoverAllowed: Bool
        }

        struct Reply: Serializable, Codable {}
    }

    struct VirtualMachineDidError: Message {
        static let id = UTMRemoteMessageClient.virtualMachineDidError

        struct Request: Serializable, Codable {
            let id: UUID
            let errorMessage: String
        }

        struct Reply: Serializable, Codable {}
    }

    // MARK: - Displays of Apple virtual machines

    /// One encoded frame of an open display. The client's reply acknowledges it: the server keeps
    /// only a few frames unacknowledged and lowers the bitrate when replies come back late.
    struct DisplayFrame: Message {
        static let id = UTMRemoteMessageClient.displayFrame

        /// Frames are large, so they skip Cod for a fixed big-endian layout: layout version (1 byte,
        /// 1), VM ID (16), frame number (4), capture time in nanoseconds of the server's clock (8),
        /// the last pointer sequence applied (4), flags (1, bit 0 keyframe), the number of
        /// parameter sets (1), each set as a 2-byte length and its bytes, then the frame: NAL units,
        /// each after its 4-byte big-endian length.
        ///
        /// Frame numbers count the frames sent, with no gaps. Frames can arrive out of order, so a
        /// client decodes them by number.
        struct Request: Serializable {
            static let layoutVersion: UInt8 = 1

            let id: UUID
            let frameNumber: UInt32
            let captureTime: UInt64
            let pointerSequence: UInt32
            let isKeyframe: Bool
            /// For a keyframe: VPS, SPS and PPS for HEVC; SPS and PPS for H.264.
            let parameterSets: [Data]
            let data: Data

            func encode() -> Data {
                var out = Data(capacity: 40 + parameterSets.reduce(0) { $0 + 2 + $1.count } + data.count)
                out.append(Self.layoutVersion)
                withUnsafeBytes(of: id.uuid) { out.append(contentsOf: $0) }
                out.appendBigEndian(frameNumber)
                out.appendBigEndian(captureTime)
                out.appendBigEndian(pointerSequence)
                out.append(isKeyframe ? 1 : 0)
                out.append(UInt8(parameterSets.count))
                for set in parameterSets {
                    out.appendBigEndian(UInt16(set.count))
                    out.append(set)
                }
                out.append(data)
                return out
            }

            static func decode(_ data: Data) throws -> Self {
                var reader = BigEndianReader(data)
                guard try reader.byte() == layoutVersion else {
                    throw BigEndianReader.ReaderError.unsupportedLayout
                }
                let id = UUID(uuid: try reader.bytes(16).withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
                let frameNumber: UInt32 = try reader.integer()
                let captureTime: UInt64 = try reader.integer()
                let pointerSequence: UInt32 = try reader.integer()
                let isKeyframe = try reader.byte() & 1 != 0
                var parameterSets: [Data] = []
                for _ in 0..<Int(try reader.byte()) {
                    let length: UInt16 = try reader.integer()
                    parameterSets.append(try reader.bytes(Int(length)))
                }
                return .init(id: id, frameNumber: frameNumber, captureTime: captureTime, pointerSequence: pointerSequence, isKeyframe: isKeyframe, parameterSets: parameterSets, data: reader.rest())
            }
        }

        typealias Reply = SerializableVoid
    }

    /// The stream of an open display changed size or codec; a keyframe with its parameter sets comes next.
    struct DisplayDidChangeFormat: Message {
        static let id = UTMRemoteMessageClient.displayDidChangeFormat

        struct Request: Serializable, Codable {
            let id: UUID
            let codec: String
            let width: Int
            let height: Int
        }

        struct Reply: Serializable, Codable {}
    }

    /// The server stopped streaming a display, for example because its virtual machine stopped.
    struct DisplayDidClose: Message {
        static let id = UTMRemoteMessageClient.displayDidClose

        struct Request: Serializable, Codable {
            let id: UUID
            let reason: String
        }

        struct Reply: Serializable, Codable {}
    }

    /// A stretch of an open display's sound, once the client asked for it. The client's reply
    /// acknowledges it: the server drops sound rather than let a queue build up. An empty `packets`
    /// list tells the client that recording stopped after an acknowledgement stall so an active
    /// foreground client can ask for sound again once the link recovers.
    struct DisplayAudio: Message {
        static let id = UTMRemoteMessageClient.displayAudio

        struct Request: Serializable, Codable {
            let id: UUID
            /// Counts the messages sent, with no gaps.
            let sequence: UInt32
            let sampleRate: Double
            let channels: Int
            /// The encoder's magic cookie, which the decoder needs.
            let magicCookie: Data
            /// AAC packets of 1024 frames each, in order.
            let packets: [Data]
        }

        typealias Reply = SerializableVoid
    }

    /// What a `CopyDisplayClipboard` copied, once the guest put it on the Mac's clipboard.
    struct DisplayClipboardDidCopy: Message {
        static let id = UTMRemoteMessageClient.displayClipboardDidCopy

        struct Request: Serializable, Codable {
            let id: UUID
            /// The copied text; nil when nothing was copied.
            let text: String?
            /// Why nothing was copied; nil when text was.
            let unavailableReason: String?
        }

        struct Reply: Serializable, Codable {}
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

/// Reads the fixed layouts of display messages.
private struct BigEndianReader {
    enum ReaderError: Error {
        case truncated
        case unsupportedLayout
    }

    private let data: Data
    private var position: Data.Index

    init(_ data: Data) {
        self.data = data
        position = data.startIndex
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, data.endIndex - position >= count else {
            throw ReaderError.truncated
        }
        defer {
            position += count
        }
        return data[position..<position + count]
    }

    mutating func byte() throws -> UInt8 {
        try bytes(1).first!
    }

    mutating func integer<T: FixedWidthInteger>() throws -> T {
        try bytes(MemoryLayout<T>.size).reduce(0) { $0 << 8 | T($1) }
    }

    mutating func rest() -> Data {
        defer {
            position = data.endIndex
        }
        return data[position...]
    }
}

// MARK: - Non-blocking multiplexed peer

enum UTMRemotePeerError: LocalizedError {
    case connectionClosed

    var errorDescription: String? {
        switch self {
        case .connectionClosed:
            return NSLocalizedString("The connection to the Mac was closed.", comment: "UTMRemotePeer")
        }
    }
}

/// Wire-compatible replacement for `SwiftConnect.Peer` that:
/// 1. Resolves `.response` frames immediately in the reader loop so re-entrant RPCs (such as
///    `listHasChanged` fetching `getVirtualMachineInformation`) never self-deadlock.
/// 2. Separates ordered real-time media/input frames from concurrent control RPCs so slow calls
///    (such as FlClash delay probes or disk queries) never stall video/audio ACKs or heartbeats.
/// 3. Enqueues outbound packets synchronously under a lock into a single FIFO writer task so
///    video frames and audio packets never overtake each other across unstructured `Task` hops.
/// 4. Fails all pending continuations when the underlying stream ends cleanly or with an error.
fileprivate struct UTMRemotePeerFlag: OptionSet {
    let rawValue: UInt8

    static let none = UTMRemotePeerFlag([])
    static let response = UTMRemotePeerFlag(rawValue: 1 << 0)
    static let error = UTMRemotePeerFlag(rawValue: 1 << 1)
}

enum UTMRemoteIncomingFrame {
    @TaskLocal static var sequence: UInt64 = 0
}

final class UTMRemotePeer<LocalID: UTMRemoteOrderedMessageID>: @unchecked Sendable {
    final class EnqueuedReply: @unchecked Sendable {
        fileprivate let state: State
        fileprivate let token: Int
        private let lock = NSLock()
        private var isConsumed = false

        fileprivate init(state: State, token: Int) {
            self.state = state
            self.token = token
        }

        deinit {
            lock.lock()
            let shouldDiscard = !isConsumed
            lock.unlock()
            if shouldDiscard {
                state.cancel(token: token)
            }
        }

        private func claimConsumption() -> Bool {
            lock.lock()
            defer {
                lock.unlock()
            }
            guard !isConsumed else {
                return false
            }
            isConsumed = true
            return true
        }

        func wait() async throws -> Data {
            try await waitWithSequence().data
        }

        func waitWithSequence() async throws -> (data: Data, rxSequence: UInt64) {
            guard claimConsumption() else {
                throw CancellationError()
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    state.awaitReply(token: token, continuation: continuation)
                }
            } onCancel: {
                state.cancel(token: token)
            }
        }
    }

    private struct OrderedRequest: Sendable {
        let message: LocalID
        let token: Int
        let sequence: UInt64
        let payload: Data
    }

    fileprivate final class State: @unchecked Sendable {
        private enum Slot {
            case pending
            case waiting(CheckedContinuation<(data: Data, rxSequence: UInt64), Error>)
            case completed(Result<(data: Data, rxSequence: UInt64), Error>)
        }

        private let lock = NSLock()
        private var nextToken: Int = 1
        private var currentOrderedSequenceValue: UInt64 = 0
        private var slots: [Int: Slot] = [:]
        private var onSuccessSequences: [Int: @Sendable (UInt64) -> Void] = [:]
        private var closedError: Error?
        private let outboundContinuation: AsyncStream<Data>.Continuation

        #if DEBUG
        var trackedSlotCountForTesting: Int {
            lock.lock()
            defer {
                lock.unlock()
            }
            return slots.count
        }
        #endif

        init(outboundContinuation: AsyncStream<Data>.Continuation) {
            self.outboundContinuation = outboundContinuation
        }

        func enqueueUnwatchedRequest(id: UInt8, payload: Data) {
            lock.lock()
            defer {
                lock.unlock()
            }
            guard closedError == nil else {
                return
            }
            let token = nextToken
            nextToken += 1
            let frame = UTMRemotePeer.encodeFrame(id: id, flags: .none, token: token, payload: payload)
            outboundContinuation.yield(frame)
        }

        func enqueueRequest(
            id: UInt8,
            payload: Data,
            onSuccessSequence: (@Sendable (UInt64) -> Void)? = nil
        ) -> Int {
            lock.lock()
            let token = nextToken
            nextToken += 1
            if let closedError = closedError {
                slots[token] = .completed(.failure(closedError))
                lock.unlock()
                return token
            }
            slots[token] = .pending
            if let onSuccessSequence = onSuccessSequence {
                onSuccessSequences[token] = onSuccessSequence
            }
            let frame = UTMRemotePeer.encodeFrame(id: id, flags: .none, token: token, payload: payload)
            outboundContinuation.yield(frame)
            lock.unlock()
            return token
        }

        func enqueueResponse(id: UInt8, flags: UTMRemotePeerFlag, token: Int, payload: Data) {
            let frame = UTMRemotePeer.encodeFrame(id: id, flags: flags, token: token, payload: payload)
            lock.lock()
            if closedError == nil {
                outboundContinuation.yield(frame)
            }
            lock.unlock()
        }

        var currentOrderedSequence: UInt64 {
            lock.lock()
            defer {
                lock.unlock()
            }
            return currentOrderedSequenceValue
        }

        func setCurrentOrderedSequence(_ sequence: UInt64) {
            lock.lock()
            currentOrderedSequenceValue = sequence
            lock.unlock()
        }

        func awaitReply(token: Int, continuation: CheckedContinuation<(data: Data, rxSequence: UInt64), Error>) {
            lock.lock()
            switch slots[token] {
            case .completed(let result):
                slots.removeValue(forKey: token)
                onSuccessSequences.removeValue(forKey: token)
                lock.unlock()
                continuation.resume(with: result)
            case .pending:
                if let closedError = closedError {
                    slots.removeValue(forKey: token)
                    onSuccessSequences.removeValue(forKey: token)
                    lock.unlock()
                    continuation.resume(throwing: closedError)
                } else {
                    slots[token] = .waiting(continuation)
                    lock.unlock()
                }
            case .waiting, .none:
                onSuccessSequences.removeValue(forKey: token)
                lock.unlock()
                continuation.resume(throwing: CancellationError())
            }
        }

        func complete(token: Int, rxSequence: UInt64, with result: Result<Data, Error>) throws {
            let sequenced = result.map { (data: $0, rxSequence: rxSequence) }
            lock.lock()
            guard token > 0 && token < nextToken else {
                lock.unlock()
                throw PeerError.invalidToken
            }
            let hook = onSuccessSequences.removeValue(forKey: token)
            let waitingContinuation: CheckedContinuation<(data: Data, rxSequence: UInt64), Error>?
            let didCompleteActiveSlot: Bool
            switch slots[token] {
            case .waiting(let continuation):
                slots.removeValue(forKey: token)
                waitingContinuation = continuation
                didCompleteActiveSlot = true
            case .pending:
                slots[token] = .completed(sequenced)
                waitingContinuation = nil
                didCompleteActiveSlot = true
            case .completed, .none:
                // Already timed out or cancelled locally; ignore the late reply.
                waitingContinuation = nil
                didCompleteActiveSlot = false
            }
            lock.unlock()
            if didCompleteActiveSlot, case .success = result {
                hook?(rxSequence)
            }
            waitingContinuation?.resume(with: sequenced)
        }

        func cancel(token: Int) {
            lock.lock()
            onSuccessSequences.removeValue(forKey: token)
            let waiting: CheckedContinuation<(data: Data, rxSequence: UInt64), Error>?
            switch slots.removeValue(forKey: token) {
            case .waiting(let continuation):
                waiting = continuation
            case .pending, .completed, .none:
                waiting = nil
            }
            lock.unlock()
            waiting?.resume(throwing: CancellationError())
        }

        func failAll(with error: Error) {
            lock.lock()
            if closedError == nil {
                closedError = error
            }
            let finalError = closedError ?? error
            onSuccessSequences.removeAll()
            var continuations: [CheckedContinuation<(data: Data, rxSequence: UInt64), Error>] = []
            for (token, slot) in slots {
                switch slot {
                case .waiting(let continuation):
                    continuations.append(continuation)
                    slots.removeValue(forKey: token)
                case .pending:
                    slots[token] = .completed(.failure(finalError))
                case .completed:
                    break
                }
            }
            outboundContinuation.finish()
            lock.unlock()
            for continuation in continuations {
                continuation.resume(throwing: finalError)
            }
        }
    }

    private let state: State
    private let closeTransport: @Sendable () -> Void
    private var readerTask: Task<Void, Never>?
    private var writerTask: Task<Void, Never>?
    private var orderedWorkerTask: Task<Void, Never>?

    convenience init(connection: Connection, localInterface: any LocalInterface<LocalID>) {
        self.init(
            incoming: connection.data,
            send: { try await connection.send(data: $0) },
            close: { connection.close() },
            localInterface: localInterface
        )
    }

    init(
        incoming: AsyncThrowingStream<Data, Error>,
        send: @escaping @Sendable (Data) async throws -> Void,
        close: @escaping @Sendable () -> Void,
        localInterface: any LocalInterface<LocalID>
    ) {
        let (outboundStream, outboundContinuation) = AsyncStream<Data>.makeStream()
        let (orderedStream, orderedContinuation) = AsyncStream<OrderedRequest>.makeStream()
        let state = State(outboundContinuation: outboundContinuation)
        self.state = state
        self.closeTransport = close

        writerTask = Task {
            for await frame in outboundStream {
                do {
                    try await send(frame)
                } catch {
                    state.failAll(with: error)
                    close()
                    break
                }
            }
        }

        orderedWorkerTask = Task { [localInterface] in
            for await item in orderedStream {
                await UTMRemoteIncomingFrame.$sequence.withValue(item.sequence) {
                    state.setCurrentOrderedSequence(item.sequence)
                    await Self.dispatchRequest(item.message, payload: item.payload, token: item.token, localInterface: localInterface, state: state)
                }
            }
        }

        readerTask = Task { [localInterface] in
            var exitError: Error = UTMRemotePeerError.connectionClosed
            var rxSequence: UInt64 = 0
            do {
                for try await var data in incoming {
                    do {
                        guard let id = data.popFirst(), let rawFlags = data.popFirst() else {
                            throw PeerError.invalidMessage
                        }
                        let flags = UTMRemotePeerFlag(rawValue: rawFlags)
                        let token = try Self.decodeULEB128(&data)
                        guard token > 0 else {
                            throw PeerError.invalidMessage
                        }
                        rxSequence &+= 1
                        let frameSequence = rxSequence
                        if flags.contains(.response) {
                            if flags.contains(.error) {
                                let message = String(data: data, encoding: .utf8) ?? ""
                                try state.complete(token: token, rxSequence: frameSequence, with: .failure(PeerError.errorMessage(message)))
                            } else {
                                try state.complete(token: token, rxSequence: frameSequence, with: .success(data))
                            }
                        } else {
                            guard let message = LocalID(rawValue: id) else {
                                throw PeerError.unsupportedMessage(id)
                            }
                            let payload = Data(data)
                            if message.isOrderedStreamMessage {
                                orderedContinuation.yield(OrderedRequest(message: message, token: token, sequence: frameSequence, payload: payload))
                            } else {
                                Task {
                                    await UTMRemoteIncomingFrame.$sequence.withValue(frameSequence) {
                                        await Self.dispatchRequest(message, payload: payload, token: token, localInterface: localInterface, state: state)
                                    }
                                }
                            }
                        }
                    } catch {
                        localInterface.handle(error: error)
                    }
                }
            } catch {
                exitError = error
            }
            orderedContinuation.finish()
            state.failAll(with: exitError)
            close()
        }
    }

    deinit {
        state.failAll(with: UTMRemotePeerError.connectionClosed)
        closeTransport()
        readerTask?.cancel()
        writerTask?.cancel()
        orderedWorkerTask?.cancel()
    }

    func close() {
        state.failAll(with: UTMRemotePeerError.connectionClosed)
        closeTransport()
        readerTask?.cancel()
        writerTask?.cancel()
        orderedWorkerTask?.cancel()
    }

    var currentOrderedSequence: UInt64 {
        state.currentOrderedSequence
    }

    #if DEBUG
    var trackedSlotCountForTesting: Int {
        state.trackedSlotCountForTesting
    }
    #endif

    /// Synchronously assigns a wire token and enqueues a one-way request whose empty acknowledgement
    /// needs no caller tracking, avoiding any slot retention in `state`.
    func enqueueFireAndForget(id: UInt8, data: Data) {
        state.enqueueUnwatchedRequest(id: id, payload: data)
    }

    /// Synchronously assigns a wire token and enqueues the pre-encoded payload into the FIFO outbound
    /// stream in the caller's exact execution order.
    func enqueuePreencoded(
        id: UInt8,
        data: Data,
        onSuccessSequence: (@Sendable (UInt64) -> Void)? = nil
    ) -> EnqueuedReply {
        let token = state.enqueueRequest(id: id, payload: data, onSuccessSequence: onSuccessSequence)
        return EnqueuedReply(state: state, token: token)
    }

    func sendWithReply(message: any MessageID, data: Data) async throws -> Data {
        try await enqueuePreencoded(id: message.rawValue, data: data).wait()
    }

    private static func dispatchRequest(
        _ message: LocalID,
        payload: Data,
        token: Int,
        localInterface: any LocalInterface<LocalID>,
        state: State
    ) async {
        do {
            let response = try await localInterface.handle(message: message, data: payload)
            state.enqueueResponse(id: message.rawValue, flags: .response, token: token, payload: response)
        } catch {
            let errorData = Data(error.localizedDescription.utf8)
            state.enqueueResponse(id: message.rawValue, flags: [.response, .error], token: token, payload: errorData)
        }
    }

    fileprivate static func encodeFrame(id: UInt8, flags: UTMRemotePeerFlag, token: Int, payload: Data) -> Data {
        let tokenBytes = encodeULEB128(token)
        var frame = Data(capacity: 2 + tokenBytes.count + payload.count)
        frame.append(id)
        frame.append(flags.rawValue)
        frame.append(tokenBytes)
        frame.append(payload)
        return frame
    }

    private static func encodeULEB128(_ value: Int) -> Data {
        precondition(value >= 0)
        var bytes: [UInt8] = []
        var copy = value
        repeat {
            var byte = UInt8(copy & 0x7F)
            copy >>= 7
            if copy != 0 {
                byte |= 0x80
            }
            bytes.append(byte)
        } while copy != 0
        return Data(bytes)
    }

    private static func decodeULEB128(_ data: inout Data) throws -> Int {
        var result = 0
        var shift = 0
        var index = data.startIndex
        let maxBits = Int.bitWidth - 1
        while true {
            guard index < data.endIndex, shift < maxBits else {
                throw PeerError.invalidMessage
            }
            let byte = data[index]
            index += 1
            let payload = Int(byte & 0x7F)
            let availableBits = maxBits - shift
            guard availableBits >= 7 || (payload >> availableBits) == 0 else {
                throw PeerError.invalidMessage
            }
            result |= payload << shift
            if byte & 0x80 == 0 {
                data = data[index...]
                return result
            }
            shift += 7
        }
    }
}

extension Message {
    static func send(_ parameters: Request, to peer: UTMRemotePeer<some UTMRemoteOrderedMessageID>) async throws -> Reply {
        try await .decode(peer.sendWithReply(message: Self.id, data: parameters.encode()))
    }
}
