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

import AVFoundation
import Combine
import CoreImage
import CoreMedia
import CoreTelephony
import Network
import SwiftConnect
import SwiftUI
import UIKit

/// The display of an Apple virtual machine streamed by UTM on a Mac.
///
/// Frames are decoded in hardware by a sample buffer display layer, in frame order. Touches and
/// keys go back to the Mac in the order they happen, one message at a time; pointer moves made
/// while one is on its way are merged, so a slow link sends fewer moves instead of a backlog.
final class UTMRemoteAppleDisplay: ObservableObject, Identifiable {
    typealias Frame = UTMRemoteMessageClient.DisplayFrame.Request

    /// How the picture is coming back, while it is.
    enum Recovery: Equatable {
        /// The app is active again after the background, where the decoder stopped.
        case resuming
        /// The connection to the Mac failed, and is being made again.
        case reconnecting
        /// The picture did not come back in time.
        case stalled
    }

    /// The Mac did not answer in time.
    struct NoAnswer: Error {}

    private static let registryLock = NSLock()
    private static var registry: [UUID: UTMRemoteAppleDisplay] = [:]
    private static let codecs = ["hevc", "h264"]
    /// How long the picture has to come back before the user is offered to connect again.
    private static let recoveryTimeout: UInt64 = 12 * NSEC_PER_SEC
    private static let pictureContext = CIContext()

    /// Frame rates and bitrates this device can ask for. A bitrate of 0 lets the Mac adapt it to the link.
    static let frameRates = [30, 60]
    static let bitrates = [0, 2_000_000, 5_000_000, 10_000_000, 20_000_000]
    /// Where the choices are kept.
    static let frameRateKey = "RemoteDisplayFrameRate"
    static let bitrateKey = "RemoteDisplayBitrate"

    /// The open display of a virtual machine, for the messages the Mac sends about it.
    static func display(for id: UUID) -> UTMRemoteAppleDisplay? {
        registryLock.lock()
        defer {
            registryLock.unlock()
        }
        return registry[id]
    }

    let id: UUID
    let name: String
    let layer = AVSampleBufferDisplayLayer()
    /// Guards the connection and the input that goes on it: a connection made again replaces both.
    private let connectionLock = NSLock()
    private var _server: UTMRemoteClient.Remote
    private var _input: InputSender
    /// How fast the stream comes in and input goes out.
    let traffic = UTMRemoteTrafficMeter()
    private let audioPlayer = UTMRemoteAudioPlayer()
    @MainActor private var roundTripTask: Task<Void, Never>?

    @MainActor @Published private(set) var size = CGSize.zero
    /// Where the pointer is, from 0 to 1 of the frame from the top left: where this device last put it.
    /// A trackpad moves it from here, and the cursor this device draws follows it, as the Mac does not
    /// stream its own.
    let pointer = CurrentValueSubject<CGPoint, Never>(CGPoint(x: 0.5, y: 0.5))
    @MainActor @Published private(set) var isOpen = false
    @MainActor @Published private(set) var closedReason: String?
    /// Frames a second this device asked for.
    @MainActor private(set) var frameRate = 60
    /// Bits a second this device asked for: 0 lets the Mac adapt it to the link.
    @MainActor private(set) var bitrate = 0
    @MainActor private(set) var isAudioEnabled = false
    /// Why the Mac sends no sound, when it was asked to.
    @MainActor @Published private(set) var audioUnavailableReason: String?
    /// Whether the stream comes through the relay rather than straight from the Mac.
    @MainActor @Published private(set) var isRelayed = false
    /// How the picture is coming back, while it is.
    @MainActor @Published private(set) var recovery: Recovery?
    /// The picture shown before the app left the foreground, which stands in while the picture comes
    /// back: the decoder stops in the background, and the layer goes black.
    @MainActor @Published private(set) var keptPicture: UIImage?
    /// The decoded frame on screen when the app was about to leave the foreground. It becomes
    /// `keptPicture` only if the picture has to come back.
    @MainActor private var keptPixelBuffer: CVPixelBuffer?
    /// Counts recoveries, so that a timer of an earlier one does not end a later one.
    @MainActor private var recoveryCount = 0
    @MainActor private var recoveryTimeoutTask: Task<Void, Never>?

    // decoding, on `queue`
    private let queue = DispatchQueue(label: "UTM Remote Apple Display")
    private var codec = ""
    private var formatDescription: CMVideoFormatDescription?
    private var expectedFrame: UInt32 = 0
    private var pendingFrames: [UInt32: Frame] = [:]
    private var needsKeyframe = true
    /// A stream opened again numbers its frames from 0: pictures carry on from its first keyframe.
    private var isStartingOver = false
    private var lateFrames = 0
    /// Set while the picture comes back, until a frame is shown again.
    private var isAwaitingPicture = false

    /// The connection to the Mac.
    private var server: UTMRemoteClient.Remote {
        connectionLock.lock()
        defer {
            connectionLock.unlock()
        }
        return _server
    }

    private var input: InputSender {
        connectionLock.lock()
        defer {
            connectionLock.unlock()
        }
        return _input
    }

    init(id: UUID, name: String, server: UTMRemoteClient.Remote) {
        self.id = id
        self.name = name
        self._server = server
        self._input = InputSender(id: id, server: server, traffic: traffic)
        self._isRelayed = Published(initialValue: server.isRelayed)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    @MainActor
    func open(frameRate: Int, bitrate: Int) async throws {
        register()
        do {
            let reply = try await server.openDisplay(id: id, codecs: Self.codecs, maxWidth: 0, maxHeight: 0, frameRate: frameRate)
            self.frameRate = frameRate
            self.bitrate = bitrate
            queue.sync {
                codec = reply.codec
            }
            size = CGSize(width: reply.width, height: reply.height)
            isOpen = true
            traffic.start()
            startTimingRoundTrips()
            // the first keyframe can arrive before this reply, when the codec was not known yet
            requestKeyframe(bitrate: bitrate > 0 ? bitrate : nil)
        } catch {
            unregister()
            throw error
        }
    }

    /// Asks for another frame rate. The Mac takes one only when a display opens, so the stream opens again.
    @MainActor
    func setFrameRate(_ frameRate: Int) async {
        guard isOpen, frameRate != self.frameRate else {
            return
        }
        do {
            let reply = try await server.openDisplay(id: id, codecs: Self.codecs, maxWidth: 0, maxHeight: 0, frameRate: frameRate)
            self.frameRate = frameRate
            queue.sync {
                codec = reply.codec
                isStartingOver = true
            }
            size = CGSize(width: reply.width, height: reply.height)
            // the new stream adapts its bitrate, unless this device fixed one, and has no sound yet
            requestKeyframe(bitrate: bitrate > 0 ? bitrate : nil)
            if isAudioEnabled {
                setAudioEnabled(true)
            }
        } catch {
            // the Mac closed the old stream before it tried to open this one
            unregister()
            isOpen = false
            closedReason = error.localizedDescription
        }
    }

    /// Times a small request to the Mac every two seconds. It goes the whole way, through a relay too,
    /// and on the connection it waits behind the picture as input does. It follows the connection when
    /// a new one replaces it.
    @MainActor
    private func startTimingRoundTrips() {
        roundTripTask?.cancel()
        let traffic = traffic
        roundTripTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let server = self?.server else {
                    return
                }
                let start = DispatchTime.now().uptimeNanoseconds
                // the lightest request the Mac answers: the virtual machines' IDs
                if (try? await server.listVirtualMachines()) != nil {
                    traffic.didMeasureRoundTrip(DispatchTime.now().uptimeNanoseconds - start)
                    traffic.didSend(UTMRemoteTrafficMeter.framing + 8)
                    traffic.didReceive(UTMRemoteTrafficMeter.framing + 64)
                } else {
                    // no answer: an old round trip would only mislead
                    traffic.didLoseRoundTrip()
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// Turns the sound on or off. The Mac sends sound only to a client that asks for it.
    @MainActor
    func setAudioEnabled(_ isEnabled: Bool) {
        isAudioEnabled = isEnabled
        audioUnavailableReason = nil
        if isEnabled {
            audioPlayer.enable()
        } else {
            audioPlayer.stop()
        }
        guard isOpen else {
            return
        }
        let server = server
        let id = id
        Task { @MainActor in
            let reason: String?
            do {
                reason = try await server.configureDisplayAudio(id: id, isEnabled: isEnabled)
            } catch {
                reason = isEnabled ? error.localizedDescription : nil
            }
            if isAudioEnabled == isEnabled {
                audioUnavailableReason = reason
            }
        }
    }

    /// Asks for another bitrate: 0 lets the Mac adapt it to the link again.
    @MainActor
    func setBitrate(_ bitrate: Int) {
        guard isOpen, bitrate != self.bitrate else {
            return
        }
        self.bitrate = bitrate
        let server = server
        let id = id
        Task {
            _ = try? await server.configureDisplay(id: id, isKeyframeRequested: false, bitrate: bitrate)
        }
    }

    @MainActor
    func close() {
        guard isOpen else {
            return
        }
        isOpen = false
        endRecovery()
        traffic.stop()
        roundTripTask?.cancel()
        audioPlayer.stop()
        unregister()
        let server = server
        let id = id
        Task {
            try? await server.closeDisplay(id: id)
        }
    }

    // MARK: - Coming back

    /// Opens the stream again on `server`: after the background, so that it starts from a keyframe
    /// whatever happened to it meanwhile, or on a connection made again. The Mac replaces the stream it
    /// had and numbers the new one's frames from 0. When the Mac answers that it cannot, as when the
    /// virtual machine stopped, the display closes with its reason.
    /// - Throws: When the Mac does not answer within `seconds`, or the connection fails: it is gone.
    @MainActor
    func reopen(on server: UTMRemoteClient.Remote, timeout seconds: Double) async throws {
        guard isOpen else {
            return
        }
        if server !== self.server {
            replaceConnection(with: server)
            isRelayed = server.isRelayed
        }
        register()
        expectNewStream()
        let id = id
        let frameRate = frameRate
        let reply: UTMRemoteMessageServer.OpenDisplay.Reply
        do {
            reply = try await Self.withDeadline(seconds) {
                try await server.openDisplay(id: id, codecs: Self.codecs, maxWidth: 0, maxHeight: 0, frameRate: frameRate)
            }
        } catch PeerError.errorMessage(let message) {
            didClose(reason: message)
            return
        }
        guard isOpen, server === self.server else {
            // closed, or opened again on another connection, meanwhile
            return
        }
        setCodec(reply.codec)
        size = CGSize(width: reply.width, height: reply.height)
        traffic.start()
        requestKeyframe(bitrate: bitrate > 0 ? bitrate : nil)
        // the new stream has no sound until asked
        if isAudioEnabled {
            setAudioEnabled(true)
        }
    }

    /// Keeps the frame on screen, before the app leaves the foreground or while the connection fails:
    /// it stands in for the picture if it has to come back.
    @MainActor
    func keepPicture() {
        guard isOpen, recovery == nil else {
            return
        }
        if #available(iOS 17.4, *) {
            keptPixelBuffer = layer.sampleBufferRenderer.displayedPixelBuffer()
        }
    }

    /// Lets go of the frame kept for a background the app did not go to.
    @MainActor
    func discardKeptPicture() {
        if recovery == nil {
            keptPixelBuffer = nil
        }
    }

    /// Shows the kept frame and a note until a frame is shown again. The decoder starts again from the
    /// next keyframe, as it can stop in the background and wait for that until reset.
    @MainActor
    func beginRecovery(_ recovery: Recovery) {
        guard isOpen else {
            return
        }
        // converted on the GPU, which an app in the background may not use: it waits for the foreground
        if keptPicture == nil, let buffer = keptPixelBuffer, UIApplication.shared.applicationState != .background {
            keptPicture = Self.picture(of: buffer)
            keptPixelBuffer = nil
        }
        self.recovery = recovery
        recoveryCount += 1
        let count = recoveryCount
        restartDecoding()
        recoveryTimeoutTask?.cancel()
        recoveryTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.recoveryTimeout)
            guard let self = self, !Task.isCancelled, self.recoveryCount == count, self.recovery != nil else {
                return
            }
            self.recovery = .stalled
        }
    }

    /// Says that the picture is not coming back, for the user to connect again.
    @MainActor
    func stall() {
        guard isOpen, recovery != nil else {
            return
        }
        recoveryTimeoutTask?.cancel()
        recovery = .stalled
    }

    /// A frame was queued for the screen again: the kept one goes once it is decoded.
    @MainActor
    private func pictureDidComeBack() {
        guard recovery != nil else {
            return
        }
        let count = recoveryCount
        recoveryTimeoutTask?.cancel()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self = self, self.recoveryCount == count else {
                return
            }
            self.endRecovery()
        }
    }

    /// The input still waiting on the old connection would never go out: it starts anew on this one.
    private func replaceConnection(with server: UTMRemoteClient.Remote) {
        connectionLock.lock()
        _server = server
        _input = InputSender(id: id, server: server, traffic: traffic)
        connectionLock.unlock()
    }

    // On `queue` without waiting for it: it may be flushing the layer, which the main thread must not wait on.

    /// Decodes again from the next keyframe, and says when a frame is shown.
    private func restartDecoding() {
        queue.async {
            self.layer.flush()
            self.needsKeyframe = true
            self.isAwaitingPicture = true
        }
    }

    /// The stream opened again numbers its frames from 0: pictures carry on from its first keyframe.
    private func expectNewStream() {
        queue.async {
            self.isStartingOver = true
            self.needsKeyframe = true
        }
    }

    private func setCodec(_ codec: String) {
        queue.async {
            self.codec = codec
        }
    }

    @MainActor
    private func endRecovery() {
        recoveryTimeoutTask?.cancel()
        recoveryTimeoutTask = nil
        recovery = nil
        keptPicture = nil
        keptPixelBuffer = nil
    }

    /// A decoded frame as a picture.
    private static func picture(of pixelBuffer: CVPixelBuffer) -> UIImage? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let picture = pictureContext.createCGImage(image, from: image.extent) else {
            return nil
        }
        return UIImage(cgImage: picture)
    }

    /// The result of `request`, or `NoAnswer` after `seconds`. A request waits for its reply for as long
    /// as its connection stays open, even when cancelled: past the deadline it is left to finish alone.
    private static func withDeadline<T>(_ seconds: Double, _ request: @escaping () async throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let result = FirstResult(continuation)
            let deadline = Task {
                try await Task.sleep(nanoseconds: UInt64(seconds * Double(NSEC_PER_SEC)))
                result.resume(with: .failure(NoAnswer()))
            }
            Task {
                do {
                    result.resume(with: .success(try await request()))
                } catch {
                    result.resume(with: .failure(error))
                }
                deadline.cancel()
            }
        }
    }

    private func register() {
        Self.registryLock.lock()
        Self.registry[id] = self
        Self.registryLock.unlock()
    }

    private func unregister() {
        Self.registryLock.lock()
        if Self.registry[id] === self {
            Self.registry.removeValue(forKey: id)
        }
        Self.registryLock.unlock()
    }

    // MARK: - From the Mac

    func receiveAudio(_ audio: UTMRemoteMessageClient.DisplayAudio.Request) {
        // the packets, their framing and the rest of the message in; the empty reply out
        traffic.didReceive(audio.packets.reduce(0) { $0 + $1.count + 8 } + audio.magicCookie.count + 48 + UTMRemoteTrafficMeter.framing)
        traffic.didSend(UTMRemoteTrafficMeter.framing)
        audioPlayer.play(packets: audio.packets, sequence: audio.sequence, sampleRate: audio.sampleRate, channels: audio.channels, magicCookie: audio.magicCookie)
    }

    func receive(_ frame: Frame) {
        // the frame's fixed layout and its framing in; the empty reply that acknowledges it out
        traffic.didReceive(frame.data.count + frame.parameterSets.reduce(0) { $0 + $1.count + 2 } + 35 + UTMRemoteTrafficMeter.framing)
        traffic.didSend(UTMRemoteTrafficMeter.framing)
        queue.async {
            self.reorder(frame)
        }
    }

    func formatDidChange(codec: String, width: Int, height: Int) {
        queue.async {
            self.codec = codec
            self.formatDescription = nil
            self.needsKeyframe = true
        }
        // the keyframe of the new format may have arrived before this notice
        requestKeyframe()
        Task { @MainActor in
            size = CGSize(width: width, height: height)
        }
    }

    func didClose(reason: String) {
        unregister()
        audioPlayer.stop()
        Task { @MainActor in
            isOpen = false
            endRecovery()
            traffic.stop()
            roundTripTask?.cancel()
            closedReason = reason
        }
    }

    // MARK: - Decoding

    /// Frames may arrive out of order: they are shown by number.
    private func reorder(_ frame: Frame) {
        if isStartingOver {
            // frames of the stream it replaced can still come: the new one starts at a keyframe
            guard frame.isKeyframe else {
                return
            }
            isStartingOver = false
            expectedFrame = frame.frameNumber
            pendingFrames.removeAll()
        }
        guard frame.frameNumber &- expectedFrame < UInt32.max / 2 else {
            // late. Many in a row mean the stream started over: carry on from its next keyframe
            lateFrames += 1
            if lateFrames >= 8 {
                lateFrames = 0
                isStartingOver = true
                requestKeyframe()
            }
            return
        }
        lateFrames = 0
        pendingFrames[frame.frameNumber] = frame
        if pendingFrames.count > 8, pendingFrames[expectedFrame] == nil, let next = pendingFrames.keys.min() {
            // a frame went missing: carry on from the next keyframe
            expectedFrame = next
            needsKeyframe = true
            requestKeyframe()
        }
        while let next = pendingFrames.removeValue(forKey: expectedFrame) {
            expectedFrame &+= 1
            show(next)
        }
    }

    private func show(_ frame: Frame) {
        if frame.isKeyframe, let format = Self.formatDescription(codec: codec, parameterSets: frame.parameterSets) {
            formatDescription = format
        }
        // nothing decodes before a keyframe whose format could be read
        guard let format = formatDescription, !needsKeyframe || frame.isKeyframe else {
            return
        }
        needsKeyframe = false
        if layer.status == .failed {
            layer.flush()
            needsKeyframe = true
            requestKeyframe()
            return
        }
        guard let sample = Self.sampleBuffer(data: frame.data, format: format) else {
            return
        }
        layer.enqueue(sample)
        if isAwaitingPicture {
            isAwaitingPicture = false
            Task { @MainActor in
                pictureDidComeBack()
            }
        }
    }

    private func requestKeyframe(bitrate: Int? = nil) {
        let server = server
        let id = id
        Task {
            _ = try? await server.configureDisplay(id: id, isKeyframeRequested: true, bitrate: bitrate)
        }
    }

    private static func formatDescription(codec: String, parameterSets: [Data]) -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty else {
            return nil
        }
        let buffers = parameterSets.map { set -> UnsafeMutablePointer<UInt8> in
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(set.count, 1))
            set.copyBytes(to: buffer, count: set.count)
            return buffer
        }
        defer {
            buffers.forEach { $0.deallocate() }
        }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = parameterSets.map(\.count)
        var format: CMFormatDescription?
        let status: OSStatus
        if codec == "hevc" {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        } else {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    /// A frame to show as soon as it is decoded.
    private static func sampleBuffer(data: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard !data.isEmpty else {
            return nil
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr, let block = block else {
            return nil
        }
        let copied = data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == kCMBlockBufferNoErr else {
            return nil
        }
        var sample: CMSampleBuffer?
        var sampleSize = data.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr, let sample = sample else {
            return nil
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let attachment = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(attachment, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    // MARK: - Input

    /// Moves the pointer to a point in 0...1 of the frame, from the top left, with these buttons held.
    func movePointer(to point: CGPoint, buttons: Int) {
        pointer.send(point)
        input.send(.pointer(point, buttons: buttons))
    }

    /// Moves the pointer by a distance in 0...1 of the frame, as a trackpad does.
    func movePointer(by delta: CGVector, buttons: Int) {
        let current = pointer.value
        movePointer(to: CGPoint(x: min(max(current.x + delta.dx, 0), 1), y: min(max(current.y + delta.dy, 0), 1)), buttons: buttons)
    }

    func click(at point: CGPoint, button: Int) {
        pointer.send(point)
        input.send(.pointer(point, buttons: 0))
        input.send(.pointer(point, buttons: button))
        input.send(.pointer(point, buttons: 0))
    }

    func scroll(deltaX: Double, deltaY: Double) {
        input.send(.scroll(deltaX: deltaX, deltaY: deltaY))
    }

    func key(_ scanCode: Int, isDown: Bool) {
        input.send(.key(scanCode, isDown: isDown))
    }

    func type(_ text: String) {
        input.send(.text(text))
    }
}

/// Sends input in the order it is queued, one message at a time: queueing happens at once, under a
/// lock, so that a key's release can never overtake its press, nor one typed character another.
private final class InputSender: @unchecked Sendable {
    enum Event {
        case pointer(CGPoint, buttons: Int)
        case scroll(deltaX: Double, deltaY: Double)
        case key(Int, isDown: Bool)
        case text(String)
    }

    private let id: UUID
    private let server: UTMRemoteClient.Remote
    private let traffic: UTMRemoteTrafficMeter
    private let lock = NSLock()
    private var queued: [Event] = []
    /// The buttons of the latest pointer event, and those held before it. A move may replace a move
    /// still waiting, but not one that presses or releases a button: the press would move with it.
    private var buttons = 0
    private var buttonsBefore = 0
    private var isSending = false
    private var sequence: UInt32 = 0

    init(id: UUID, server: UTMRemoteClient.Remote, traffic: UTMRemoteTrafficMeter) {
        self.id = id
        self.server = server
        self.traffic = traffic
    }

    func send(_ event: Event) {
        lock.lock()
        // a move replaces a move still waiting with the same buttons
        if case .pointer(_, let buttons) = event, case .pointer = queued.last, buttons == self.buttons, buttons == buttonsBefore {
            queued[queued.count - 1] = event
        } else {
            if case .pointer(_, let buttons) = event {
                buttonsBefore = self.buttons
                self.buttons = buttons
            }
            queued.append(event)
        }
        let isStarting = !isSending
        isSending = true
        lock.unlock()
        if isStarting {
            Task {
                await drain()
            }
        }
    }

    /// The next event to send, or nil when there is none and sending stops.
    private func next() -> Event? {
        lock.lock()
        defer {
            lock.unlock()
        }
        guard !queued.isEmpty else {
            isSending = false
            return nil
        }
        return queued.removeFirst()
    }

    private func drain() async {
        while let event = next() {
            traffic.didSend(Self.size(of: event))
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                switch event {
                case .pointer(let point, let buttons):
                    sequence &+= 1
                    try await server.sendDisplayPointer(id: id, sequence: sequence, x: Double(point.x), y: Double(point.y), buttons: buttons)
                case .scroll(let deltaX, let deltaY):
                    try await server.sendDisplayScroll(id: id, deltaX: deltaX, deltaY: deltaY, isLines: false)
                case .key(let scanCode, let isDown):
                    try await server.sendDisplayKey(id: id, scanCode: scanCode, isDown: isDown)
                case .text(let text):
                    try await server.sendDisplayText(id: id, text: text)
                }
                traffic.didMeasureRoundTrip(DispatchTime.now().uptimeNanoseconds - start)
            } catch {
                logger.debug("remote display input failed: \(error.localizedDescription)")
            }
        }
    }

    /// About how many bytes an event takes on the way out: its fields, the display's ID and framing.
    private static func size(of event: Event) -> Int {
        let fields: Int
        switch event {
        case .pointer:
            fields = 4 + 8 + 8 + 8
        case .scroll:
            fields = 8 + 8 + 1
        case .key:
            fields = 8 + 1
        case .text(let text):
            fields = 8 + text.utf8.count
        }
        return 16 + fields + UTMRemoteTrafficMeter.framing
    }
}

/// Resumes a continuation with the first result it is given, and ignores the rest.
private final class FirstResult<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// How fast the stream comes in and input goes out, over each second while the display is open, and
/// how long a round trip to the Mac takes.
final class UTMRemoteTrafficMeter: ObservableObject, @unchecked Sendable {
    /// A message's framing on the connection: its length, ID, flags and reply token.
    static let framing = 12

    /// Bytes a second, in and out.
    @Published private(set) var received: Double = 0
    @Published private(set) var sent: Double = 0
    /// The round trip to the Mac in milliseconds: the median of the latest, nil before the first.
    @Published private(set) var roundTrip: Double?

    private let lock = NSLock()
    private var receivedBytes = 0
    private var sentBytes = 0
    private var roundTrips: [UInt64] = []
    private var timer: Timer?

    func didReceive(_ bytes: Int) {
        lock.lock()
        receivedBytes += bytes
        lock.unlock()
    }

    func didSend(_ bytes: Int) {
        lock.lock()
        sentBytes += bytes
        lock.unlock()
    }

    func didLoseRoundTrip() {
        lock.lock()
        roundTrips.removeAll()
        lock.unlock()
    }

    func didMeasureRoundTrip(_ nanoseconds: UInt64) {
        lock.lock()
        roundTrips.append(nanoseconds)
        if roundTrips.count > 7 {
            roundTrips.removeFirst(roundTrips.count - 7)
        }
        lock.unlock()
    }

    @MainActor
    func start() {
        guard timer == nil else {
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.sample()
        }
    }

    @MainActor
    func stop() {
        timer?.invalidate()
        timer = nil
        received = 0
        sent = 0
        roundTrip = nil
        lock.lock()
        roundTrips.removeAll()
        lock.unlock()
    }

    private func sample() {
        lock.lock()
        let bytesIn = receivedBytes
        let bytesOut = sentBytes
        receivedBytes = 0
        sentBytes = 0
        let latest = roundTrips.sorted()
        lock.unlock()
        received = Double(bytesIn)
        sent = Double(bytesOut)
        roundTrip = latest.isEmpty ? nil : Double(latest[latest.count / 2]) / 1_000_000
    }

    /// Green for a quick round trip, yellow for a slow one, red for one that lags.
    static func color(ofRoundTrip milliseconds: Double) -> Color {
        milliseconds < 50 ? .green : milliseconds < 150 ? .yellow : .red
    }

    /// A rate for the status strip, such as 146 KB/s.
    static func format(_ bytesPerSecond: Double) -> String {
        switch bytesPerSecond {
        case ..<1000:
            return "\(Int(bytesPerSecond)) B/s"
        case ..<1_000_000:
            return "\(Int((bytesPerSecond / 1000).rounded())) KB/s"
        default:
            return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        }
    }
}

// MARK: - Views

/// The display. On a screen taller than wide, the picture sits above a Mac keyboard and trackpad, as
/// on a MacBook; on a wider one the picture fills it, and the keyboard floats over it. On the picture,
/// a tap clicks there, two fingers tap for a right click and scroll, and, as on a touch screen, a finger
/// drags and a long press right-clicks; with Touch Screen off, a finger moves the pointer and a long
/// press drags.
struct UTMRemoteAppleDisplayView: View {
    @ObservedObject var display: UTMRemoteAppleDisplay
    /// Called when the user asks to connect again, as the picture did not come back by itself.
    let onReconnect: () -> Void
    /// Called when the user closes the display.
    let onClose: () -> Void
    /// The least room the status strip takes above the picture, where the screen has no safe area there.
    private static let minimumStatusBarHeight: CGFloat = 20
    @AppStorage("RemoteKeyboardTheme") private var theme = UTMRemoteKeyboardTheme.silver
    @AppStorage(UTMRemoteAppleDisplay.frameRateKey) private var frameRate = 60
    @AppStorage(UTMRemoteAppleDisplay.bitrateKey) private var bitrate = 0
    @AppStorage("RemoteDisplayAudio") private var isAudioEnabled = true
    @AppStorage("RemoteDisplayTouchScreen") private var isTouchScreen = true
    @State private var isDeckShown = true
    @State private var isFloatingKeyboardShown = false
    @State private var floatingKeyboardOffset = CGSize.zero
    @State private var isToolbarExpanded = false
    @StateObject private var keyboard: UTMRemoteMacKeyboardModel
    @StateObject private var deviceStatus = UTMRemoteDeviceStatus()

    init(display: UTMRemoteAppleDisplay, onReconnect: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.display = display
        self.onReconnect = onReconnect
        self.onClose = onClose
        _keyboard = StateObject(wrappedValue: UTMRemoteMacKeyboardModel { scanCode, isDown in
            display.key(scanCode, isDown: isDown)
        })
    }

    var body: some View {
        GeometryReader { geometry in
            let isWide = geometry.size.width > geometry.size.height
            ZStack {
                if !isWide && isDeckShown {
                    macBook
                } else {
                    picture(isWide: isWide)
                }
                if let reason = display.closedReason {
                    Text(reason)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden()
        .onChange(of: frameRate) { newValue in
            Task {
                await display.setFrameRate(newValue)
            }
        }
        .onChange(of: bitrate) { newValue in
            display.setBitrate(newValue)
        }
        .onChange(of: isAudioEnabled) { newValue in
            display.setAudioEnabled(newValue)
        }
        .onAppear {
            display.setAudioEnabled(isAudioEnabled)
        }
        .onDisappear {
            display.close()
        }
    }

    /// The picture above the keyboard deck, as on a MacBook. With the status bar gone, the picture goes
    /// up as far as the screen's rounded corners and anything covering the screen, such as a camera,
    /// allow. On a foldable phone it stays above the fold, where an Apple logo sits instead.
    private var macBook: some View {
        GeometryReader { screen in
            let layout = UTMRemoteMacBookLayout(screen: screen, video: display.size)
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    Color.black
                    remoteScreen(showsCursor: true)
                        .frame(width: layout.picture.width, height: layout.picture.height)
                        .padding(.leading, layout.picture.minX)
                        .padding(.top, layout.picture.minY)
                    if let hinge = layout.hinge {
                        Image(systemName: "apple.logo")
                            .font(.system(size: min(hinge.height * 0.5, 16)))
                            .foregroundColor(Color(white: 0.4))
                            .frame(width: screen.size.width, height: hinge.height)
                            .padding(.top, hinge.minY)
                    }
                    statusBar(width: screen.size.width, height: layout.picture.minY, cornerRadius: layout.cornerRadius, isWide: false)
                }
                .frame(height: layout.deckTop)
                UTMRemoteKeyboardDeck(model: keyboard, display: display, theme: theme)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    /// The picture across the screen, under the strip where the status bar was. On a screen wider than
    /// tall, the picture sits in the middle, with as much black below it as above, and the Mac keyboard
    /// floats over it.
    private func picture(isWide: Bool) -> some View {
        GeometryReader { screen in
            let video = display.size
            let aspect = video.width > 0 && video.height > 0 ? video.height / video.width : 0.625
            let minimumStrip = max(screen.safeAreaInsets.top, Self.minimumStatusBarHeight)
            // both bars at least as tall as the strip needs and the home indicator takes
            let minimumMargin = isWide ? max(minimumStrip, screen.safeAreaInsets.bottom) : minimumStrip
            let height = max(0, min(screen.size.width * aspect, screen.size.height - minimumMargin * (isWide ? 2 : 1)))
            let stripHeight = isWide ? (screen.size.height - height) / 2 : minimumStrip
            ZStack(alignment: .top) {
                Color.black
                remoteScreen(showsCursor: false)
                    .frame(width: height / aspect, height: height)
                    .padding(.top, stripHeight)
                if isWide && isFloatingKeyboardShown {
                    UTMRemoteFloatingKeyboard(model: keyboard, theme: theme, width: min(screen.size.width * 0.62, 760), offset: $floatingKeyboardOffset)
                        .padding(.bottom, 12 + screen.safeAreaInsets.bottom)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                statusBar(width: screen.size.width, height: stripHeight, cornerRadius: UTMRemoteMacBookLayout.cornerRadius(of: screen), isWide: isWide)
            }
        }
        // on a wide screen the bottom bar reaches the bottom edge, to match the top one
        .ignoresSafeArea(.container, edges: isWide ? .all : [.top, .horizontal])
    }

    /// The picture, and while it comes back, the last one shown before, with a note that says why.
    private func remoteScreen(showsCursor: Bool) -> some View {
        DisplayRepresentable(display: display, showsCursor: showsCursor, isTouchScreen: isTouchScreen)
            .overlay {
                if let recovery = display.recovery {
                    ZStack {
                        if let picture = display.keptPicture {
                            Image(uiImage: picture)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .overlay(Color.black.opacity(0.25))
                                .allowsHitTesting(false)
                        }
                        UTMRemoteRecoveryNote(recovery: recovery, onReconnect: onReconnect) {
                            display.close()
                            onClose()
                        }
                        .padding()
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.25), value: display.recovery)
    }

    /// The strip where the status bar was, across the top of the screen, and the display's buttons,
    /// which open below it on demand.
    private func statusBar(width: CGFloat, height: CGFloat, cornerRadius: CGFloat, isWide: Bool) -> some View {
        let inset = UTMRemoteMacBookLayout.cornerInset(radius: cornerRadius, atHeight: height / 2) + 10
        return VStack(alignment: .trailing, spacing: 0) {
            UTMRemoteStatusBar(status: deviceStatus, traffic: display.traffic, isRelayed: display.isRelayed, isExpanded: $isToolbarExpanded)
                .padding(.horizontal, inset)
                .frame(width: width, height: height)
            if isToolbarExpanded {
                toolbar(isWide: isWide)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(width: width, alignment: .trailing)
    }

    /// The display's buttons, in a capsule that opens below the status strip.
    private func toolbar(isWide: Bool) -> some View {
        HStack {
            toolbarButtons(isWide: isWide)
        }
        .labelStyle(.iconOnly)
        .font(.title2)
        .padding(8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func toolbarButtons(isWide: Bool) -> some View {
        Button {
            if isWide {
                isFloatingKeyboardShown.toggle()
            } else {
                isDeckShown.toggle()
            }
        } label: {
            Label("Keyboard", systemImage: "keyboard")
        }
        Menu {
            Picker(selection: $frameRate) {
                ForEach(UTMRemoteAppleDisplay.frameRates, id: \.self) { frameRate in
                    Text("\(frameRate) fps").tag(frameRate)
                }
            } label: {
                Label("Frame Rate", systemImage: "film")
            }
            Picker(selection: $bitrate) {
                ForEach(UTMRemoteAppleDisplay.bitrates, id: \.self) { bitrate in
                    if bitrate > 0 {
                        Text("\(bitrate / 1_000_000) Mbit/s").tag(bitrate)
                    } else {
                        Text("Automatic").tag(bitrate)
                    }
                }
            } label: {
                Label("Bitrate", systemImage: "speedometer")
            }
            Picker(selection: $theme) {
                ForEach(UTMRemoteKeyboardTheme.allCases) { theme in
                    Text(theme.title).tag(theme)
                }
            } label: {
                Label("Keyboard Color", systemImage: "paintpalette")
            }
            Toggle(isOn: $isTouchScreen) {
                Label("Touch Screen", systemImage: "hand.point.up.left")
            }
            Toggle(isOn: $isAudioEnabled) {
                Label("Sound", systemImage: "speaker.wave.2")
            }
            if let reason = display.audioUnavailableReason {
                Text(reason)
            }
        } label: {
            Label("Display Options", systemImage: "slider.horizontal.3")
        }
        .pickerStyle(.menu)
        Button {
            display.close()
            onClose()
        } label: {
            Label("Close", systemImage: "xmark.circle")
        }
    }
}

/// Says why the picture is still, or black, while it comes back, and offers to connect again when it
/// does not.
private struct UTMRemoteRecoveryNote: View {
    let recovery: UTMRemoteAppleDisplay.Recovery
    let onReconnect: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                if recovery != .stalled {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                }
                Text(message)
            }
            if recovery == .stalled {
                HStack(spacing: 12) {
                    Button(action: onReconnect) {
                        Text("Reconnect")
                    }
                    Button(action: onClose) {
                        Text("Close")
                    }
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
        }
        .font(.callout)
        .foregroundColor(.white)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        // touches go on to the picture, except to the buttons
        .allowsHitTesting(recovery == .stalled)
    }

    private var message: LocalizedStringKey {
        switch recovery {
        case .resuming:
            return "Resuming the display…"
        case .reconnecting:
            return "Reconnecting to the Mac…"
        case .stalled:
            return "The display did not come back."
        }
    }
}

/// Where the picture, a foldable phone's fold and the keyboard deck go on a screen taller than wide, in
/// the space of a reader that starts at the top of the screen.
private struct UTMRemoteMacBookLayout {
    private static let minimumHingeHeight: CGFloat = 28
    private static let occlusionGap: CGFloat = 4

    /// The picture: as large as fits, at its own shape.
    let picture: CGRect
    /// A band across the fold, which the picture stays clear of.
    let hinge: CGRect?
    /// Where the keyboard deck starts.
    let deckTop: CGFloat
    /// The radius of the screen's top corners, or 0 if it is not known.
    let cornerRadius: CGFloat

    /// The radius of the top corners of a screen that `screen` covers from its top edge.
    static func cornerRadius(of screen: GeometryProxy) -> CGFloat {
        if #available(iOS 27.0, *), let radii = screen.concentricCornerRadii {
            return max(radii.topLeading, radii.topTrailing)
        }
        return 0
    }

    /// How far from the side of the screen something `y` from its top has to be to clear a rounded corner.
    static func cornerInset(radius: CGFloat, atHeight y: CGFloat) -> CGFloat {
        guard radius > 0, y < radius else {
            return 0
        }
        return radius - (radius * radius - (radius - y) * (radius - y)).squareRoot()
    }

    init(screen: GeometryProxy, video: CGSize) {
        let cornerRadius = Self.cornerRadius(of: screen)
        var occlusions: [CGRect]?
        var fold: CGRect?
        if #available(iOS 27.1, *) {
            occlusions = screen.reservedRegions(kind: .occlusion).map(\.frame)
            fold = screen.reservedRegions(kind: .division, options: .includeInactive)
                .map { region in
                    let margins = region.margins
                    return CGRect(x: region.frame.minX - margins.leading,
                                  y: region.frame.minY - margins.top,
                                  width: region.frame.width + margins.leading + margins.trailing,
                                  height: region.frame.height + margins.top + margins.bottom)
                }
                .first { $0.width > $0.height }
        }
        self.init(size: screen.size, safeTop: screen.safeAreaInsets.top, video: video, cornerRadius: cornerRadius, occlusions: occlusions, fold: fold)
    }

    /// - Parameter occlusions: What covers the screen, or nil if that is not known: the picture then
    ///   starts no higher than the safe area.
    init(size: CGSize, safeTop: CGFloat, video: CGSize, cornerRadius radius: CGFloat, occlusions: [CGRect]?, fold: CGRect?) {
        let aspect = video.width > 0 && video.height > 0 ? video.height / video.width : 0.625
        let hinge = fold.map { fold in
            // room for the logo where the fold itself is thin
            let height = max(fold.height, Self.minimumHingeHeight)
            return CGRect(x: 0, y: fold.midY - height / 2, width: size.width, height: height)
        }
        let bottom = hinge?.minY ?? size.height - UTMRemoteKeyboardDeck.minimumHeight(forWidth: size.width)
        let topOcclusions = (occlusions ?? []).filter { $0.maxY < size.height / 4 }
        // a wider picture comes nearer the corners, so it has to start lower
        func top(forWidth width: CGFloat) -> CGFloat {
            let margin = (size.width - width) / 2
            var top = occlusions == nil ? safeTop : 0
            // its corners stay inside the screen's rounded ones
            top = max(top, Self.cornerInset(radius: radius, atHeight: margin))
            for occlusion in topOcclusions where occlusion.maxX > margin && occlusion.minX < size.width - margin {
                top = max(top, occlusion.maxY + Self.occlusionGap)
            }
            return top
        }
        // the tallest picture that still fits above the bottom
        var low: CGFloat = 0
        var high = max(0, min(size.width * aspect, bottom))
        for _ in 0..<24 {
            let height = (low + high) / 2
            if top(forWidth: height / aspect) + height <= bottom {
                low = height
            } else {
                high = height
            }
        }
        let width = low / aspect
        picture = CGRect(x: (size.width - width) / 2, y: top(forWidth: width), width: width, height: low)
        self.hinge = hinge
        deckTop = hinge?.maxY ?? picture.maxY
        cornerRadius = radius
    }
}

/// The phone's battery and network, which the display shows in place of the status bar it hides.
@MainActor
private final class UTMRemoteDeviceStatus: ObservableObject {
    enum Link: Equatable {
        case none
        case wifi
        case wired
        /// With its generation, such as 5G, when it is known.
        case cellular(String?)
        case other
    }

    @Published private(set) var link = Link.none
    @Published private(set) var batteryLevel: Float = -1
    @Published private(set) var isCharging = false

    private let monitor = NWPathMonitor()
    private let telephony = CTTelephonyNetworkInfo()
    private var cancellables: Set<AnyCancellable> = []

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBattery()
        NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateBattery()
            }
            .store(in: &cancellables)
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.update(path)
            }
        }
        monitor.start(queue: DispatchQueue(label: "UTM Remote Network Status"))
    }

    deinit {
        monitor.cancel()
    }

    var batteryPercent: Int? {
        batteryLevel >= 0 ? Int((batteryLevel * 100).rounded()) : nil
    }

    var batterySymbol: String {
        if isCharging {
            return "battery.100.bolt"
        }
        switch batteryLevel {
        case ..<0:
            return "battery.100"
        case ..<0.13:
            return "battery.0"
        case ..<0.38:
            return "battery.25"
        case ..<0.63:
            return "battery.50"
        case ..<0.88:
            return "battery.75"
        default:
            return "battery.100"
        }
    }

    var batteryColor: Color {
        if isCharging {
            return .green
        } else if batteryLevel >= 0 && batteryLevel < 0.2 {
            return .red
        } else {
            return .white
        }
    }

    private func updateBattery() {
        let device = UIDevice.current
        batteryLevel = device.batteryLevel
        isCharging = device.batteryState == .charging || device.batteryState == .full
    }

    private func update(_ path: NWPath) {
        if path.status != .satisfied {
            link = .none
        } else if path.usesInterfaceType(.wifi) {
            link = .wifi
        } else if path.usesInterfaceType(.wiredEthernet) {
            link = .wired
        } else if path.usesInterfaceType(.cellular) {
            link = .cellular(cellularGeneration)
        } else {
            link = .other
        }
    }

    /// The generation of the mobile network carrying data.
    private var cellularGeneration: String? {
        let technologies = telephony.serviceCurrentRadioAccessTechnology ?? [:]
        guard let technology = telephony.dataServiceIdentifier.flatMap({ technologies[$0] }) ?? technologies.values.first else {
            return nil
        }
        switch technology {
        case CTRadioAccessTechnologyNR, CTRadioAccessTechnologyNRNSA:
            return "5G"
        case CTRadioAccessTechnologyLTE:
            return "4G"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA, CTRadioAccessTechnologyHSUPA,
             CTRadioAccessTechnologyCDMAEVDORev0, CTRadioAccessTechnologyCDMAEVDORevA, CTRadioAccessTechnologyCDMAEVDORevB,
             CTRadioAccessTechnologyeHRPD:
            return "3G"
        case CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyCDMA1x:
            return "2G"
        default:
            return nil
        }
    }
}

/// Where the hidden status bar was: the phone's network and how it reaches the Mac on one side, its
/// battery on the other, and a button that opens or hides the display's buttons.
private struct UTMRemoteStatusBar: View {
    @ObservedObject var status: UTMRemoteDeviceStatus
    @ObservedObject var traffic: UTMRemoteTrafficMeter
    let isRelayed: Bool
    @Binding var isExpanded: Bool

    var body: some View {
        HStack(spacing: 6) {
            link
            Image(systemName: isRelayed ? "cloud" : "link")
                .accessibilityLabel(isRelayed ? Text("Through the relay") : Text("Direct connection"))
            Text(verbatim: "↓ \(UTMRemoteTrafficMeter.format(traffic.received))  ↑ \(UTMRemoteTrafficMeter.format(traffic.sent))")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
                .padding(.leading, 4)
            if let roundTrip = traffic.roundTrip {
                HStack(spacing: 2) {
                    Image(systemName: "stopwatch")
                    Text(verbatim: "\(Int(roundTrip.rounded())) ms")
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundColor(UTMRemoteTrafficMeter.color(ofRoundTrip: roundTrip))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Round trip to the Mac"))
                .accessibilityValue(Text(verbatim: "\(Int(roundTrip.rounded())) ms"))
                .padding(.leading, 4)
            }
            Spacer(minLength: 16)
            if let percent = status.batteryPercent {
                Text(verbatim: "\(percent)%")
            }
            Image(systemName: status.batterySymbol)
                .foregroundColor(status.batteryColor)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                Image(systemName: isExpanded ? "chevron.up" : "slider.horizontal.3")
                    .frame(width: 36, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Display Options"))
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundColor(.white)
    }

    @ViewBuilder
    private var link: some View {
        switch status.link {
        case .wifi:
            Image(systemName: "wifi")
        case .wired:
            Image(systemName: "cable.connector")
        case .cellular(let generation?):
            Text(verbatim: generation)
        case .cellular(nil):
            Image(systemName: "antenna.radiowaves.left.and.right")
        case .other:
            Image(systemName: "network")
        case .none:
            Image(systemName: "wifi.slash")
        }
    }
}

private struct DisplayRepresentable: UIViewRepresentable {
    let display: UTMRemoteAppleDisplay
    /// Whether to draw the pointer: a trackpad moves it without touching the picture.
    let showsCursor: Bool
    let isTouchScreen: Bool

    func makeUIView(context: Context) -> RemoteAppleDisplayUIView {
        RemoteAppleDisplayUIView(display: display)
    }

    func updateUIView(_ view: RemoteAppleDisplayUIView, context: Context) {
        view.videoSize = display.size
        view.showsCursor = showsCursor
        view.isTouchScreen = isTouchScreen
    }
}

private final class RemoteAppleDisplayUIView: UIView, UIKeyInput {
    private let display: UTMRemoteAppleDisplay
    private var dragButtons = 0
    /// As on a touch screen, a finger drags and holding it right-clicks. Otherwise a finger moves the
    /// pointer, and holding it first makes it drag.
    var isTouchScreen = true
    var videoSize = CGSize.zero {
        didSet {
            updateCursor()
        }
    }
    var showsCursor = false {
        didSet {
            cursor.isHidden = !showsCursor
            updateCursor()
        }
    }
    private let cursor = CAShapeLayer()
    private var pointerObserver: AnyCancellable?
    private let noKeyboard = UIView(frame: .zero)

    /// An arrow with its tip at the origin.
    private static let arrow: CGPath = {
        let path = UIBezierPath()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 0, y: 17))
        path.addLine(to: CGPoint(x: 4.2, y: 13))
        path.addLine(to: CGPoint(x: 7, y: 19.5))
        path.addLine(to: CGPoint(x: 9.6, y: 18.4))
        path.addLine(to: CGPoint(x: 6.9, y: 12))
        path.addLine(to: CGPoint(x: 12, y: 12))
        path.close()
        return path.cgPath
    }()

    init(display: UTMRemoteAppleDisplay) {
        self.display = display
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(display.layer)
        cursor.path = Self.arrow
        cursor.fillColor = UIColor.black.cgColor
        cursor.strokeColor = UIColor.white.cgColor
        cursor.lineWidth = 1.5
        cursor.lineJoin = .round
        cursor.anchorPoint = .zero
        cursor.bounds = CGRect(x: 0, y: 0, width: 13, height: 20)
        cursor.isHidden = true
        layer.addSublayer(cursor)
        pointerObserver = display.pointer.sink { [weak self] _ in
            self?.updateCursor()
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped(_:)))
        rightTap.numberOfTouchesRequired = 2
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.3
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = []
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.allowedScrollTypesMask = .all
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        for recognizer in [tap, rightTap, press, pan, scroll, hover] {
            addGestureRecognizer(recognizer)
        }
        pan.require(toFail: press)
        // no undo, redo or paste bar above the keyboard: keys go to the virtual machine
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.layer.frame = bounds
        CATransaction.commit()
        updateCursor()
    }

    /// Where the picture is in the view.
    private var videoRect: CGRect {
        videoSize.width > 0 && videoSize.height > 0 ? AVMakeRect(aspectRatio: videoSize, insideRect: bounds) : bounds
    }

    /// A point of the view as a point of the frame, from 0 to 1 from the top left.
    private func framePoint(_ point: CGPoint) -> CGPoint {
        let video = videoRect
        return CGPoint(x: min(max((point.x - video.minX) / max(video.width, 1), 0), 1),
                       y: min(max((point.y - video.minY) / max(video.height, 1), 0), 1))
    }

    private func updateCursor() {
        guard showsCursor else {
            return
        }
        let video = videoRect
        let point = display.pointer.value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursor.position = CGPoint(x: video.minX + point.x * video.width, y: video.minY + point.y * video.height)
        CATransaction.commit()
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: framePoint(recognizer.location(in: self)), button: 1)
    }

    @objc private func rightTapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: framePoint(recognizer.location(in: self)), button: 2)
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        let point = framePoint(recognizer.location(in: self))
        if isTouchScreen {
            if recognizer.state == .began {
                display.click(at: point, button: 2)
            }
            return
        }
        switch recognizer.state {
        case .began:
            dragButtons = 1
            display.movePointer(to: point, buttons: 1)
        case .changed:
            display.movePointer(to: point, buttons: dragButtons)
        default:
            dragButtons = 0
            display.movePointer(to: point, buttons: 0)
        }
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        let location = recognizer.location(in: self)
        guard isTouchScreen else {
            display.movePointer(to: framePoint(location), buttons: 0)
            return
        }
        switch recognizer.state {
        case .began:
            // the drag starts where the finger came down, before it moved far enough to count as one
            let translation = recognizer.translation(in: self)
            let start = framePoint(CGPoint(x: location.x - translation.x, y: location.y - translation.y))
            dragButtons = 1
            display.movePointer(to: start, buttons: 0)
            display.movePointer(to: start, buttons: 1)
            display.movePointer(to: framePoint(location), buttons: 1)
        case .changed:
            display.movePointer(to: framePoint(location), buttons: 1)
        default:
            dragButtons = 0
            display.movePointer(to: framePoint(location), buttons: 0)
        }
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        // the deltas are a scroll wheel's, and in a guest with natural scrolling (macOS's default) turning
        // the wheel up moves the content up: fingers moving up turn it up, so the content follows them
        display.scroll(deltaX: -Double(translation.x), deltaY: -Double(translation.y))
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        display.movePointer(to: framePoint(recognizer.location(in: self)), buttons: dragButtons)
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool {
        true
    }

    /// No software keyboard: the on-screen Mac keyboard takes its place. As first responder, the view
    /// still gets a hardware keyboard's keys.
    override var inputView: UIView? {
        noKeyboard
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // a hardware keyboard works without showing the software one
        if window != nil {
            becomeFirstResponder()
        }
    }

    var hasText: Bool {
        true
    }

    /// iOS's three-finger editing gestures, undo and copy, would take the trackpad's swipes.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        .none
    }

    func insertText(_ text: String) {
        if text == "\n" {
            display.key(0x1C, isDown: true)
            display.key(0x1C, isDown: false)
        } else {
            display.type(Self.typeable(text))
        }
    }

    /// Typographic punctuation a keyboard can still produce, as the ASCII that key presses make.
    private static func typeable(_ text: String) -> String {
        text.replacingOccurrences(of: "[“”„]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[‘’‚]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "…", with: "...")
            .replacingOccurrences(of: "—", with: "--")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    func deleteBackward() {
        display.key(0x0E, isDown: true)
        display.key(0x0E, isDown: false)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = presses.filter { press in
            guard let key = press.key else {
                return true
            }
            let scanCode = Int(hidToPs2(key.keyCode))
            guard scanCode != 0 else {
                return true
            }
            display.key(scanCode, isDown: true)
            return false
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = presses.filter { press in
            guard let key = press.key else {
                return true
            }
            let scanCode = Int(hidToPs2(key.keyCode))
            guard scanCode != 0 else {
                return true
            }
            display.key(scanCode, isDown: false)
            return false
        }
        if !unhandled.isEmpty {
            super.pressesEnded(unhandled, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}

extension VMRemoteData {
    /// The state of a virtual machine on the Mac, as words: an Apple virtual machine is not loaded
    /// here, so this is how the list and its controls show what it is doing.
    var remoteStateDescription: String {
        switch remoteState {
        case .stopped: return NSLocalizedString("Stopped", comment: "UTMRemoteAppleDisplay")
        case .starting: return NSLocalizedString("Starting", comment: "UTMRemoteAppleDisplay")
        case .started: return NSLocalizedString("Running", comment: "UTMRemoteAppleDisplay")
        case .pausing: return NSLocalizedString("Pausing", comment: "UTMRemoteAppleDisplay")
        case .paused: return NSLocalizedString("Paused", comment: "UTMRemoteAppleDisplay")
        case .resuming: return NSLocalizedString("Resuming", comment: "UTMRemoteAppleDisplay")
        case .saving: return NSLocalizedString("Saving", comment: "UTMRemoteAppleDisplay")
        case .restoring: return NSLocalizedString("Restoring", comment: "UTMRemoteAppleDisplay")
        case .stopping: return NSLocalizedString("Stopping", comment: "UTMRemoteAppleDisplay")
        }
    }
}

/// Power buttons for an Apple virtual machine on the Mac, and its display once it runs.
struct UTMRemoteAppleVMControlsView: View {
    @ObservedObject var vm: VMRemoteData
    @EnvironmentObject private var data: UTMData
    @AppStorage(UTMRemoteAppleDisplay.frameRateKey) private var frameRate = 60
    @AppStorage(UTMRemoteAppleDisplay.bitrateKey) private var bitrate = 0
    @State private var isBusy = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 12) {
            Text(vm.remoteStateDescription)
                .font(.headline)
            HStack {
                switch vm.remoteState {
                case .stopped:
                    Button("Start") {
                        perform { server in
                            _ = try await server.startVirtualMachine(id: vm.id, options: [])
                        }
                    }
                case .started:
                    Button("Open Display") {
                        perform { server in
                            let display = UTMRemoteAppleDisplay(id: vm.id, name: vm.detailsTitleLabel, server: server)
                            try await display.open(frameRate: frameRate, bitrate: bitrate)
                            (data as? UTMRemoteData)?.appleDisplay = display
                        }
                    }
                    Button("Pause") {
                        perform { server in
                            try await server.pauseVirtualMachine(id: vm.id)
                        }
                    }
                    Button("Stop", role: .destructive) {
                        perform { server in
                            try await server.stopVirtualMachine(id: vm.id, method: .request)
                        }
                    }
                case .paused:
                    Button("Resume") {
                        perform { server in
                            try await server.resumeVirtualMachine(id: vm.id)
                        }
                    }
                default:
                    ProgressView()
                }
            }
            .buttonStyle(.bordered)
            .disabled(isBusy)
            if let errorMessage = errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .lineLimit(nil)
            }
        }
        .padding()
    }

    private func perform(_ action: @escaping (UTMRemoteClient.Remote) async throws -> Void) {
        guard let remoteData = data as? UTMRemoteData else {
            return
        }
        isBusy = true
        errorMessage = nil
        Task { @MainActor in
            do {
                try await action(await remoteData.remoteClient.server)
            } catch {
                errorMessage = error.localizedDescription
            }
            isBusy = false
        }
    }
}
