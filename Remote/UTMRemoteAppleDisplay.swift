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
import SwiftConnect
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The display of an Apple virtual machine streamed by UTM on a Mac.
///
/// Frames are decoded in hardware by a sample buffer display layer, in frame order. Touches, clicks
/// and keys go back to the Mac in the order they happen, one message at a time; pointer moves made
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
    static let frameRates = [10, 15, 30, 60]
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
    @MainActor @Published private(set) var keptPicture: PlatformImage?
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
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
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
        if #available(iOS 17.4, macOS 14.4, *) {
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
        if keptPicture == nil, let buffer = keptPixelBuffer, !Self.isInBackground {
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
    private static func picture(of pixelBuffer: CVPixelBuffer) -> PlatformImage? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let picture = pictureContext.createCGImage(image, from: image.extent) else {
            return nil
        }
        #if os(macOS)
        return NSImage(cgImage: picture, size: .zero)
        #else
        return UIImage(cgImage: picture)
        #endif
    }

    /// Whether the app is in the background, where it may not use the GPU. A Mac app never is.
    @MainActor
    private static var isInBackground: Bool {
        #if os(macOS)
        false
        #else
        UIApplication.shared.applicationState == .background
        #endif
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

    /// Scrolls as a wheel turned by these deltas: in pixels, or in lines as a mouse's wheel does.
    func scroll(deltaX: Double, deltaY: Double, isLines: Bool = false) {
        input.send(.scroll(deltaX: deltaX, deltaY: deltaY, isLines: isLines))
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
        case scroll(deltaX: Double, deltaY: Double, isLines: Bool)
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
                case .scroll(let deltaX, let deltaY, let isLines):
                    try await server.sendDisplayScroll(id: id, deltaX: deltaX, deltaY: deltaY, isLines: isLines)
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
