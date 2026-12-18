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

import Foundation
import AppKit
import CoreMedia
import CoreVideo
import SwiftConnect
import VideoToolbox

/// Streams the display of one Apple virtual machine to one UTM Remote client, and applies the
/// client's keyboard and pointer input.
///
/// Frames come from the VM's display window at up to the client's frame rate, are encoded in
/// hardware and sent as `DisplayFrame` messages; the client's reply to a frame acknowledges it.
/// Only enough frames to cover the base round trip stay unacknowledged, and the bitrate drops when
/// acknowledgements come back late, so a slow link such as a relay doesn't build up a queue.
@MainActor
final class UTMRemoteDisplaySession {
    typealias Client = UTMRemoteMessageClient
    typealias Server = UTMRemoteMessageServer

    enum Codec: String {
        case hevc
        case h264
    }

    private static let initialDirectBitrate = 4_000_000.0
    private static let initialRelayedBitrate = 2_000_000.0
    private static let minBitrate = 500_000.0
    private static let maxBitrate = 40_000_000.0
    /// How long a sent frame may go unacknowledged before the session closes and frees its encoder and audio tap.
    private static let unacknowledgedTimeout: UInt64 = 15_000_000_000
    /// Sliding window over which base round-trip samples stay valid, and how long continuous multi-frame flight may
    /// run without a natural single-frame sample before draining once to refresh base RTT.
    private static let minRoundTripWindow: UInt64 = 12_000_000_000
    private static let probeInterval: UInt64 = 15_000_000_000
    private static let maxProbeDrainTime: UInt64 = 1_000_000_000
    /// How long the display may give no picture before the session closes.
    private static let missingPictureTimeout: UInt64 = 5_000_000_000
    /// A redraw takes the main thread for a while: at most this often.
    private static let minimumRedrawInterval: UInt64 = 33_000_000
    /// While a redrawn picture stays still and the client sends no input, it is redrawn only this often.
    private static let stillRedrawInterval: UInt64 = 250_000_000
    /// After client input, a redrawn picture is redrawn at full rate this long: a sleeping display
    /// takes about a second to light up.
    private static let inputRedrawTime: UInt64 = 2_000_000_000
    /// How long the picture settles after it changes, or after a frame too big for the bitrate.
    private static let settleTime: UInt64 = 500_000_000
    /// While a small change settles, the unchanged picture goes again only after these delays: a picture
    /// that changes a few times a second (a blinking text cursor) shouldn't stream at the full frame rate.
    private static let settleDelays: [UInt64] = [100_000_000, 250_000_000, settleTime]
    /// A still, settled picture is sent again only this often.
    private static let stillRefreshInterval: UInt64 = 1_000_000_000
    /// How long the guest's clipboard sharing gets to take text from the Mac's clipboard before it is pasted.
    private static let pasteDelay: UInt64 = 1_000_000_000
    /// How long the guest gets to put its selection on the Mac's clipboard once it is copied.
    private static let copyTimeout: UInt64 = 3_000_000_000

    let vmID: UUID
    private weak var vm: (any UTMRemoteDisplayableVirtualMachine)?
    private let peer: UTMRemotePeer<Server>
    private let onClose: (UTMRemoteDisplaySession) -> Void
    private let codecs: [Codec]
    private let maxWidth: Int
    private let maxHeight: Int
    private let frameRate: Int
    private var source: UTMAppleRemoteDisplaySource = .automatic
    private var encoder: DisplayEncoder?
    private var transfer: VTPixelTransferSession?
    private var frameTimer: DispatchSourceTimer?
    private var audio: UTMRemoteAudioSession?
    private var bitrateTimer: DispatchSourceTimer?
    private(set) var isClosed = false

    // pacing
    private var nextFrameNumber: UInt32 = 0
    private var encoding = 0
    private var unacknowledged: [UInt32: UInt64] = [:]
    /// Frames sent when no earlier frame was still in flight, whose round trip has no self-induced queue in it.
    private var isolatedFrames: Set<UInt32> = []
    private var baseRoundTripSamples: [(time: UInt64, rtt: UInt64)] = []
    private var minRoundTrip = UInt64.max
    private var recentRoundTrips: [Double] = []
    private var lastBaseSampleTime: UInt64 = 0
    private var probeStartedAt: UInt64 = 0
    private var isProbing = false
    private var probeFrame: UInt32?
    private var isKeyframeRequested = true
    private var bitrate = initialDirectBitrate
    private var isBitrateFixed = false
    private var windowTicks = 0
    private var windowSkips = 0
    private var missingPictureSince: UInt64?
    private var lastRedraw: UInt64?
    private var lastPictureChange: UInt64 = 0
    private var settleFramesSent = 0
    /// When a change or a keyframe last took more than half its share of the bitrate: the encoder sharpens
    /// such a picture over the frames that follow, so they keep going at full rate. Those frames don't count
    /// themselves: at a low bitrate, every frame fills its share.
    private var lastLargeFrame: UInt64 = 0
    private var lastEncode: UInt64 = 0
    private var lastInput: UInt64 = 0

    // input
    private var pointerSequence: UInt32 = 0
    private var pointer = CGPoint(x: 0.5, y: 0.5)
    private var heldScanCodes: Set<Int> = []
    private var keyboard: Task<Void, Never>?

    // statistics
    private var started = now()
    private var ticks = 0
    private var framesSent = 0
    private var keyframesSent = 0
    private var bytesSent = 0
    private var skippedForPacing = 0
    private var ticksWithoutPicture = 0
    private var droppedByEncoder = 0
    private var copyFailures = 0
    private var surfaceFrames = 0
    private var redrawFrames = 0
    private var generationChanges = 0
    private var skippedUnchanged = 0
    private var lastGeneration: UInt64?
    private var lastSource: UTMAppleRemoteDisplaySource?
    private var captureTime: UInt64 = 0
    private var encodeTime: UInt64 = 0
    private var roundTripTime: UInt64 = 0
    private var acknowledgements = 0

    private var provider: UTMAppleRemoteDisplayProvider? {
        vm?.remoteDisplayProvider
    }

    /// The stream as the client sees it.
    var format: Server.OpenDisplay.Reply {
        let usesFlClash = (vm as? any UTMFlClashMachine)?.flClashSettings != nil
        return .init(codec: encoder?.codec.rawValue ?? "",
                     width: encoder?.width ?? 0,
                     height: encoder?.height ?? 0,
                     canShareClipboard: clipboardUnavailableReason == nil,
                     usesFlClash: usesFlClash)
    }

    init(vm: any UTMRemoteDisplayableVirtualMachine, id: UUID, request: Server.OpenDisplay.Request, peer: UTMRemotePeer<Server>, isRelayed: Bool = false, onClose: @escaping (UTMRemoteDisplaySession) -> Void) throws {
        self.vm = vm
        self.vmID = id
        self.peer = peer
        self.onClose = onClose
        self.codecs = request.codecs.compactMap(Codec.init(rawValue:))
        self.maxWidth = max(0, request.maxWidth)
        self.maxHeight = max(0, request.maxHeight)
        self.frameRate = request.frameRate > 0 ? min(request.frameRate, 120) : 60
        if let target = request.bitrate, target > 0 {
            self.isBitrateFixed = true
            self.bitrate = min(max(Double(target), Self.minBitrate), Self.maxBitrate)
        } else {
            self.bitrate = isRelayed ? Self.initialRelayedBitrate : Self.initialDirectBitrate
        }
        self.lastBaseSampleTime = Self.now()
        guard vm.state == .started else {
            throw UTMRemoteDisplayError.notRunning
        }
        guard let provider = provider else {
            throw UTMRemoteDisplayError.displayNotOpen
        }
        guard !codecs.isEmpty else {
            throw UTMRemoteDisplayError.noSupportedCodec
        }
        guard let frame = provider.remoteDisplayFrame(source: source) else {
            throw UTMRemoteDisplayError.noPicture
        }
        let (width, height) = streamSize(of: frame.pixelBuffer)
        encoder = try makeEncoder(width: width, height: height)
    }

    func start() {
        started = Self.now()
        frameTimer = Self.timer(every: 1.0 / Double(frameRate)) { [weak self] in
            self?.tick()
        }
        bitrateTimer = Self.timer(every: 0.25) { [weak self] in
            self?.adaptBitrate()
        }
        logger.debug("remote display of \(vmID): \(format.codec) \(format.width)x\(format.height) at up to \(frameRate) fps")
    }

    func close(reason: String, notifyClient: Bool = true) {
        guard !isClosed else {
            return
        }
        isClosed = true
        frameTimer?.cancel()
        bitrateTimer?.cancel()
        keyboard?.cancel()
        encoder?.invalidate()
        encoder = nil
        audio?.stop()
        audio = nil
        releaseInput()
        onClose(self)
        logger.debug("remote display of \(vmID) closed: \(reason)")
        if notifyClient {
            let request = Client.DisplayDidClose.Request(id: vmID, reason: reason)
            if let encoded = try? request.encode() {
                let reply = peer.enqueuePreencoded(id: Client.DisplayDidClose.id.rawValue, data: encoded)
                Task {
                    _ = try? await reply.wait()
                }
            }
        }
    }

    // MARK: - Frames

    private func tick() {
        guard !isClosed else {
            return
        }
        ticks += 1
        windowTicks += 1
        let now = Self.now()
        guard let vm = vm, vm.state != .stopped, vm.state != .stopping else {
            close(reason: NSLocalizedString("The virtual machine stopped.", comment: "UTMRemoteDisplaySession"))
            return
        }
        guard vm.state == .started else {
            // paused, or saving its state: the picture does not change
            return
        }
        if source != .surface, let lastRedraw = lastRedraw {
            let isStill = !isKeyframeRequested && now - max(lastPictureChange, lastLargeFrame) > Self.settleTime && now - lastInput > Self.inputRedrawTime
            if now - lastRedraw < (isStill ? Self.stillRedrawInterval : Self.minimumRedrawInterval) {
                return
            }
        }
        if isProbing && probeFrame == nil && now &- probeStartedAt > Self.maxProbeDrainTime {
            // Do not stall picture emission if an in-flight frame takes over a second to drain.
            isProbing = false
            lastBaseSampleTime = now
        } else if !isProbing && acknowledgements > 0 && now &- lastBaseSampleTime > Self.probeInterval {
            // Only drain once when continuous multi-frame flight has run for 15s without any natural isolated frame.
            isProbing = true
            probeStartedAt = now
        }
        let inFlight = encoding + unacknowledged.count
        if isProbing ? (inFlight > 0 || probeFrame != nil) : inFlight >= allowedInFlight() {
            skippedForPacing += 1
            // Probe drains are intentional measurement pauses, not congestion drops: counting them in windowSkips
            // would falsely cut bitrate by 20% on high-RTT links.
            if !isProbing {
                windowSkips += 1
            }
            return
        }
        guard let provider = provider, let frame = provider.remoteDisplayFrame(source: source) else {
            ticksWithoutPicture += 1
            if let since = missingPictureSince {
                if now - since > Self.missingPictureTimeout {
                    close(reason: NSLocalizedString("The virtual machine's display is no longer open on the Mac.", comment: "UTMRemoteDisplaySession"))
                }
            } else {
                missingPictureSince = now
            }
            return
        }
        missingPictureSince = nil
        // a redraw counts even when its picture is skipped: the next one waits for it
        lastRedraw = frame.source == .surface ? nil : now
        // Each client needs its own independently decodable picture when capture
        // switches between a surface and a redraw, even at the same resolution.
        let sourceChanged = lastSource != frame.source
        if sourceChanged {
            lastSource = frame.source
            isKeyframeRequested = true
        }
        let isChange = sourceChanged || frame.generation != lastGeneration
        if isChange {
            generationChanges += 1
            lastGeneration = frame.generation
            lastPictureChange = now
            settleFramesSent = 0
        } else if !isKeyframeRequested && now - lastLargeFrame >= Self.settleTime {
            // an unchanged picture goes again only to settle, or once in a while
            if settleFramesSent < Self.settleDelays.count && now - lastPictureChange >= Self.settleDelays[settleFramesSent] {
                settleFramesSent += 1
            } else if now - lastEncode < Self.stillRefreshInterval {
                skippedUnchanged += 1
                return
            }
        }
        if frame.source == .surface {
            surfaceFrames += 1
        } else {
            redrawFrames += 1
        }
        let (width, height) = streamSize(of: frame.pixelBuffer)
        if encoder?.width != width || encoder?.height != height {
            do {
                try reconfigure(width: width, height: height)
            } catch {
                close(reason: error.localizedDescription)
                return
            }
        }
        guard let encoder = encoder, let buffer = copy(frame.pixelBuffer, for: encoder) else {
            copyFailures += 1
            return
        }
        let captured = Self.now()
        captureTime += captured - now
        let isKeyframe = isKeyframeRequested
        isKeyframeRequested = false
        lastEncode = now
        if isKeyframe {
            lastPictureChange = now
            settleFramesSent = 0
        }
        let isProbe = isProbing
        let sequence = pointerSequence
        encoding += 1
        encoder.encode(buffer, time: captured, forceKeyframe: isKeyframe) { [weak self] encoded in
            Task { @MainActor in
                self?.send(encoded, capturedAt: captured, isChange: isChange, requestedKeyframe: isKeyframe, pointerSequence: sequence, isProbe: isProbe, by: encoder)
            }
        }
    }

    private func send(_ encoded: EncodedFrame?, capturedAt captured: UInt64, isChange: Bool, requestedKeyframe: Bool, pointerSequence sequence: UInt32, isProbe: Bool, by frameEncoder: DisplayEncoder) {
        encoding = max(0, encoding - 1)
        guard !isClosed else {
            return
        }
        guard let encoded = encoded, frameEncoder === encoder else {
            // the rate controller may drop a frame; a frame from a replaced encoder is useless
            if requestedKeyframe && frameEncoder === encoder {
                isKeyframeRequested = true
            }
            droppedByEncoder += 1
            return
        }
        if requestedKeyframe && !encoded.isKeyframe {
            isKeyframeRequested = true
        }
        let number = nextFrameNumber
        nextFrameNumber &+= 1
        let wasPipelineEmpty = unacknowledged.isEmpty && encoding == 0
        if wasPipelineEmpty {
            isolatedFrames.insert(number)
        }
        if isProbe && isProbing {
            probeFrame = number
        }
        let request = Client.DisplayFrame.Request(id: vmID,
                                                  frameNumber: number,
                                                  captureTime: captured,
                                                  pointerSequence: sequence,
                                                  isKeyframe: encoded.isKeyframe,
                                                  parameterSets: encoded.parameterSets,
                                                  data: encoded.data)
        let payload = request.encode()
        unacknowledged[number] = Self.now()
        if (isChange || encoded.isKeyframe) && Double(payload.count * 8) > bitrate / Double(frameRate) / 2 {
            lastLargeFrame = max(lastLargeFrame, captured)
        }
        framesSent += 1
        bytesSent += encoded.data.count
        keyframesSent += encoded.isKeyframe ? 1 : 0
        encodeTime += encoded.encodedAt - captured
        // Enqueue synchronously on @MainActor so wire transmission strictly preserves frameNumber order.
        let reply = peer.enqueuePreencoded(id: Client.DisplayFrame.id.rawValue, data: payload)
        Task {
            do {
                _ = try await reply.wait()
                self.acknowledged(number)
            } catch {
                self.close(reason: String.localizedStringWithFormat(NSLocalizedString("The client stopped acknowledging frames: %@", comment: "UTMRemoteDisplaySession"), error.localizedDescription), notifyClient: false)
            }
        }
    }

    private func acknowledged(_ number: UInt32) {
        let wasIsolated = isolatedFrames.remove(number) != nil
        guard let sentAt = unacknowledged.removeValue(forKey: number) else {
            return
        }
        let now = Self.now()
        let roundTrip = now &- sentAt
        if probeFrame == number {
            probeFrame = nil
            isProbing = false
            recordBaseRoundTrip(roundTrip, at: now)
        } else if wasIsolated {
            recordBaseRoundTrip(roundTrip, at: now)
        } else if roundTrip < minRoundTrip {
            recordBaseRoundTrip(roundTrip, at: now, refreshesProbeTimer: false)
        } else {
            pruneBaseRoundTrips(now: now, fallback: roundTrip)
        }
        recentRoundTrips.append(Double(roundTrip) / 1e6)
        roundTripTime += roundTrip
        acknowledgements += 1
    }

    private func recordBaseRoundTrip(_ roundTrip: UInt64, at now: UInt64, refreshesProbeTimer: Bool = true) {
        baseRoundTripSamples.append((time: now, rtt: roundTrip))
        if refreshesProbeTimer {
            lastBaseSampleTime = now
        }
        pruneBaseRoundTrips(now: now)
    }

    private func pruneBaseRoundTrips(now: UInt64, fallback: UInt64? = nil) {
        baseRoundTripSamples.removeAll { now &- $0.time > Self.minRoundTripWindow }
        if let minimum = baseRoundTripSamples.map(\.rtt).min() {
            minRoundTrip = minimum
        } else if let fallback = fallback {
            minRoundTrip = fallback
        }
    }

    /// Frames allowed in flight: enough to cover the base round trip at the frame rate, plus one.
    private func allowedInFlight() -> Int {
        let interval = 1e9 / Double(frameRate)
        let base = minRoundTrip == .max ? 0 : Double(minRoundTrip)
        return max(1, Int((base / interval).rounded(.up))) + 1
    }

    /// Lowers the bitrate when acknowledgements come back later than the base round trip (a queue
    /// is building somewhere) or pacing skips many frames; raises it slowly otherwise.
    private func adaptBitrate() {
        let now = Self.now()
        audio?.checkStalled(now: now)
        if let oldest = unacknowledged.values.min(), now &- oldest > Self.unacknowledgedTimeout {
            close(reason: NSLocalizedString("The client stopped acknowledging frames.", comment: "UTMRemoteDisplaySession"), notifyClient: false)
            return
        }
        defer {
            recentRoundTrips.removeAll(keepingCapacity: true)
            windowTicks = 0
            windowSkips = 0
        }
        guard !isBitrateFixed, let encoder = encoder else {
            return
        }
        let interval = 1000 / Double(frameRate)
        let skipRatio = windowTicks > 0 ? Double(windowSkips) / Double(windowTicks) : 0
        guard !recentRoundTrips.isEmpty else {
            if skipRatio > 0.2, let oldest = unacknowledged.values.min() {
                let ageMs = Double(now &- oldest) / 1e6
                let baseMs = minRoundTrip == .max ? 500 : Double(minRoundTrip) / 1e6
                if ageMs > baseMs + interval {
                    bitrate = max(Self.minBitrate, bitrate * 0.8)
                    encoder.setBitrate(Int(bitrate))
                }
            }
            return
        }
        let sorted = recentRoundTrips.sorted()
        let queueing = sorted[sorted.count / 2] - (minRoundTrip == .max ? 0 : Double(minRoundTrip) / 1e6)
        if queueing > interval || skipRatio > 0.2 {
            bitrate = max(Self.minBitrate, bitrate * 0.8)
            encoder.setBitrate(Int(bitrate))
        } else if queueing < interval / 2 && skipRatio < 0.05 && bitrate < Self.maxBitrate {
            bitrate = min(Self.maxBitrate, bitrate * 1.08)
            encoder.setBitrate(Int(bitrate))
        }
    }

    private func streamSize(of buffer: CVPixelBuffer) -> (Int, Int) {
        let width = Double(CVPixelBufferGetWidth(buffer))
        let height = Double(CVPixelBufferGetHeight(buffer))
        let scale = min(1, maxWidth > 0 ? Double(maxWidth) / width : 1, maxHeight > 0 ? Double(maxHeight) / height : 1)
        // encoders want even sizes
        return (max(16, Int(width * scale) & ~1), max(16, Int(height * scale) & ~1))
    }

    private func makeEncoder(width: Int, height: Int) throws -> DisplayEncoder {
        var lastError: Error = UTMRemoteDisplayError.noSupportedCodec
        for codec in codecs {
            do {
                return try DisplayEncoder(codec: codec, width: width, height: height, frameRate: frameRate, bitrate: Int(bitrate))
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// A new encoder for a new size; the client learns the new format before the keyframe that follows.
    private func reconfigure(width: Int, height: Int) throws {
        encoder?.invalidate()
        encoder = try makeEncoder(width: width, height: height)
        isKeyframeRequested = true
        let request = Client.DisplayDidChangeFormat.Request(id: vmID, codec: format.codec, width: width, height: height)
        if let encoded = try? request.encode() {
            let reply = peer.enqueuePreencoded(id: Client.DisplayDidChangeFormat.id.rawValue, data: encoded)
            Task {
                _ = try? await reply.wait()
            }
        }
        logger.debug("remote display of \(vmID) is now \(width)x\(height)")
    }

    /// Copies a frame into one of the encoder's buffers, scaling and converting it: the source
    /// keeps changing under the encoder otherwise.
    private func copy(_ source: CVPixelBuffer, for encoder: DisplayEncoder) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        if let pool = encoder.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created)
        }
        if created == nil {
            // the encoder has no pool until it is ready: a buffer of the format it prefers will do
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
            CVPixelBufferCreate(kCFAllocatorDefault, encoder.width, encoder.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &created)
        }
        guard let destination = created else {
            return nil
        }
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
        }
        guard let transfer = transfer, VTPixelTransferSessionTransferImage(transfer, from: source, to: destination) == noErr else {
            return nil
        }
        return destination
    }

    // MARK: - Input

    private func inputProvider() throws -> UTMAppleRemoteDisplayProvider {
        guard !isClosed else {
            throw UTMRemoteDisplayError.notOpen
        }
        guard let provider = provider else {
            throw UTMRemoteDisplayError.displayNotOpen
        }
        return provider
    }

    func movePointer(_ request: Server.SendDisplayPointer.Request) throws {
        let point = CGPoint(x: request.x, y: request.y)
        guard try inputProvider().sendRemotePointer(at: point, buttons: request.buttons) else {
            throw UTMRemoteDisplayError.displayNotOpen
        }
        pointer = point
        pointerSequence = request.sequence
        lastInput = Self.now()
    }

    func scroll(_ request: Server.SendDisplayScroll.Request) throws {
        guard try inputProvider().sendRemoteScroll(deltaX: request.deltaX, deltaY: request.deltaY, isLines: request.isLines) else {
            throw UTMRemoteDisplayError.displayNotOpen
        }
        lastInput = Self.now()
    }

    /// Presses or releases a key, after any text still being typed.
    func press(_ request: Server.SendDisplayKey.Request) throws {
        let provider = try inputProvider()
        guard let keyCode = AppleKeyCodes.fromScanCode[request.scanCode] else {
            throw UTMRemoteDisplayError.unknownScanCode(request.scanCode)
        }
        let scanCode = request.scanCode
        let isDown = request.isDown
        lastInput = Self.now()
        enqueueKeyboard { [weak self] in
            guard !isDown || self?.isClosed == false else {
                return
            }
            if isDown {
                self?.heldScanCodes.insert(scanCode)
            } else {
                self?.heldScanCodes.remove(scanCode)
            }
            _ = provider.sendKey(keyCode, isDown: isDown)
        }
    }

    /// Presses and releases keys in order, 10 ms apart, after any text still being typed. A key this Mac does not know
    /// is left out, not the others with it, which may release a modifier. Releases still go out once the display has
    /// closed, presses do not.
    func press(_ request: Server.SendDisplayKeys.Request) throws {
        let provider = try inputProvider()
        guard request.scanCodes.count == request.isDown.count else {
            throw UTMRemoteDisplayError.malformedKeys
        }
        var keys: [(scanCode: Int, keyCode: UInt16, isDown: Bool)] = []
        for (scanCode, isDown) in zip(request.scanCodes, request.isDown) {
            guard let keyCode = AppleKeyCodes.fromScanCode[scanCode] else {
                logger.debug("remote display of \(vmID): unknown scan code \(scanCode)")
                continue
            }
            keys.append((scanCode, keyCode, isDown))
        }
        lastInput = Self.now()
        enqueueKeyboard { [weak self] in
            for (index, key) in keys.enumerated() {
                if index > 0 {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                // after close, every key is up: one pressed now would stay down
                guard !key.isDown || self?.isClosed == false else {
                    continue
                }
                if key.isDown {
                    self?.heldScanCodes.insert(key.scanCode)
                } else {
                    self?.heldScanCodes.remove(key.scanCode)
                }
                _ = provider.sendKey(key.keyCode, isDown: key.isDown)
            }
        }
    }

    /// Types text in the background, so frames keep flowing while it types.
    func type(_ text: String) throws {
        let provider = try inputProvider()
        lastInput = Self.now()
        enqueueKeyboard {
            let recorded = RecordedKeys()
            await VMKeyboardMap().mapText(text) { scanCode in
                recorded.append(Int(scanCode), isDown: false)
            } keyDown: { scanCode in
                recorded.append(Int(scanCode), isDown: true)
            }
            var pressed: Set<UInt16> = []
            defer {
                for keyCode in pressed {
                    _ = provider.sendKey(keyCode, isDown: false)
                }
            }
            for (scanCode, isDown) in recorded.keys {
                guard !Task.isCancelled else {
                    return
                }
                if let keyCode = AppleKeyCodes.fromScanCode[scanCode] {
                    if isDown {
                        pressed.insert(keyCode)
                    } else {
                        pressed.remove(keyCode)
                    }
                    _ = provider.sendKey(keyCode, isDown: isDown)
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
        }
    }

    private func enqueueKeyboard(_ action: @escaping @MainActor () async -> Void) {
        let previous = keyboard
        keyboard = Task {
            await previous?.value
            guard !Task.isCancelled else {
                return
            }
            await action()
        }
    }

    /// Lets go of every key and button this client holds.
    private func releaseInput() {
        guard let provider = provider else {
            heldScanCodes.removeAll()
            return
        }
        for scanCode in heldScanCodes {
            if let keyCode = AppleKeyCodes.fromScanCode[scanCode] {
                _ = provider.sendKey(keyCode, isDown: false)
            }
        }
        heldScanCodes.removeAll()
        _ = provider.sendRemotePointer(at: pointer, buttons: 0)
    }

    // MARK: - Clipboard

    /// Why text cannot go through the Mac's clipboard to and from the guest; nil when it can. With clipboard
    /// sharing on, the guest already sees what is on the Mac's clipboard, so a client reads nothing more.
    /// Only a macOS guest copies and pastes with Command-C and Command-V.
    private var clipboardUnavailableReason: String? {
        guard let vm = vm as? UTMAppleVirtualMachine, vm.config.system.boot.operatingSystem == .macOS else {
            return NSLocalizedString("Only a macOS virtual machine shares its clipboard this way.", comment: "UTMRemoteDisplaySession")
        }
        guard vm.config.virtualization.hasClipboardSharing else {
            return NSLocalizedString("Turn on Enable Clipboard Sharing in the virtual machine's settings under Virtualization, and install the guest tools in the virtual machine.", comment: "UTMRemoteDisplaySession")
        }
        return nil
    }

    /// Puts text on the Mac's clipboard, when there is any, and presses Command-V after the keys before it, once
    /// the guest had time to take new text. Returns at once, so that frames keep flowing: why nothing is pasted,
    /// if so.
    func paste(_ text: String?, pastes: Bool) throws -> String? {
        if let reason = clipboardUnavailableReason {
            return reason
        }
        let provider = try inputProvider()
        lastInput = Self.now()
        if let text = text {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        if pastes {
            let isNewText = text != nil
            enqueueKeyboard { [weak self] in
                if isNewText {
                    try? await Task.sleep(nanoseconds: Self.pasteDelay)
                }
                await self?.pressCommand(with: 0x2F, on: provider)
            }
        }
        return nil
    }

    /// Presses Command-C after the keys before it. Returns at once, so that frames keep flowing: why nothing is
    /// copied, if so. The text the guest puts on the Mac's clipboard follows in `DisplayClipboardDidCopy`; what
    /// was there before is never sent, as nothing is if the clipboard does not change in time.
    func copy() throws -> String? {
        if let reason = clipboardUnavailableReason {
            return reason
        }
        if #available(macOS 15.4, *), NSPasteboard.general.accessBehavior == .alwaysDeny {
            return NSLocalizedString("This Mac does not let UTM read the clipboard. Allow it for UTM in System Settings under Privacy & Security.", comment: "UTMRemoteDisplaySession")
        }
        let provider = try inputProvider()
        lastInput = Self.now()
        let changeCount = NSPasteboard.general.changeCount
        enqueueKeyboard { [weak self] in
            await self?.pressCommand(with: 0x2E, on: provider)
        }
        let pressed = keyboard
        Task { [weak self] in
            await pressed?.value
            let copied = await Self.copiedText(after: changeCount)
            guard let self = self, !self.isClosed else {
                return
            }
            let request = Client.DisplayClipboardDidCopy.Request(id: self.vmID, text: copied.text, unavailableReason: copied.reason)
            _ = try? await Client.DisplayClipboardDidCopy.send(request, to: self.peer)
        }
        return nil
    }

    /// The text on the Mac's clipboard once it changes from `changeCount`, or why there is none.
    private static func copiedText(after changeCount: Int) async -> (text: String?, reason: String?) {
        let deadline = now() + copyTimeout
        while NSPasteboard.general.changeCount == changeCount {
            guard now() < deadline else {
                return (nil, NSLocalizedString("Nothing was copied in the virtual machine. Select something first, and check that its guest tools are installed.", comment: "UTMRemoteDisplaySession"))
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // Virtualization may fetch the guest's text only as it is read, and may need the main thread to
        let text = await Task.detached {
            NSPasteboard.general.string(forType: .string)
        }.value
        guard let text = text else {
            return (nil, NSLocalizedString("What was copied is not text.", comment: "UTMRemoteDisplaySession"))
        }
        return (text, nil)
    }

    /// Presses a key with Command, as a shortcut is typed; `scanCode` is the key's PC scan code. A Command key the
    /// client holds stays held, for the client to release.
    private func pressCommand(with scanCode: Int, on provider: UTMAppleRemoteDisplayProvider) async {
        guard let key = AppleKeyCodes.fromScanCode[scanCode], let command = AppleKeyCodes.fromScanCode[0xE05B] else {
            return
        }
        var keys = [(key, true), (key, false)]
        if heldScanCodes.isDisjoint(with: [0xE05B, 0xE05C]) {
            keys = [(command, true)] + keys + [(command, false)]
        }
        for (keyCode, isDown) in keys {
            _ = provider.sendKey(keyCode, isDown: isDown)
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - Sound

    /// Starts or stops sending the virtual machine's sound; why there is none, if so.
    func setAudio(isEnabled: Bool) -> String? {
        guard isEnabled else {
            audio?.stop()
            audio = nil
            return nil
        }
        if let existing = audio, !existing.isRunning {
            audio = nil
        }
        guard audio == nil, !isClosed else {
            return nil
        }
        do {
            // the sound of the machine whose display this is: its own, or else what Virtualization's processes play
            if let source = try vm?.makeRemoteAudioSource(bitrate: UTMRemoteAudioSession.bitrate) {
                audio = try UTMRemoteAudioSession(vmID: vmID, peer: peer, source: source)
            } else {
                audio = try UTMRemoteAudioSession(vmID: vmID, peer: peer)
            }
            return nil
        } catch {
            logger.debug("remote sound of \(vmID) is unavailable: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    // MARK: - Configuration and diagnostics

    func configure(_ request: Server.ConfigureDisplay.Request) -> String {
        if request.isKeyframeRequested {
            isKeyframeRequested = true
        }
        if let name = request.source, let source = UTMAppleRemoteDisplaySource(rawValue: name) {
            self.source = source
        }
        if let target = request.bitrate {
            isBitrateFixed = target > 0
            if target > 0 {
                let clamped = min(max(Double(target), Self.minBitrate), Self.maxBitrate)
                bitrate = clamped
                encoder?.setBitrate(Int(clamped))
            }
        }
        return diagnostics()
    }

    func diagnostics() -> String {
        func ms(_ total: UInt64, _ count: Int) -> Double {
            count > 0 ? (Double(total) / Double(count) / 1e4).rounded() / 100 : 0
        }
        let elapsed = max(Double(Self.now() - started) / 1e9, 0.001)
        var info: [String: Any] = [
            "codec": format.codec,
            "size": [format.width, format.height],
            "frameRate": frameRate,
            "source": source.rawValue,
            "bitrate": Int(bitrate),
            "isBitrateFixed": isBitrateFixed,
            "seconds": (elapsed * 10).rounded() / 10,
            "ticks": ticks,
            "framesSent": framesSent,
            "framesPerSecond": (Double(framesSent) / elapsed * 10).rounded() / 10,
            "keyframesSent": keyframesSent,
            "megabitsPerSecond": (Double(bytesSent) * 8 / elapsed / 1e4).rounded() / 100,
            "skippedForPacing": skippedForPacing,
            "ticksWithoutPicture": ticksWithoutPicture,
            "droppedByEncoder": droppedByEncoder,
            "copyFailures": copyFailures,
            "surfaceFrames": surfaceFrames,
            "redrawFrames": redrawFrames,
            "generationChanges": generationChanges,
            "skippedUnchanged": skippedUnchanged,
            "captureMs": ms(captureTime, surfaceFrames + redrawFrames),
            "encodeMs": ms(encodeTime, framesSent),
            "roundTripMs": ms(roundTripTime, acknowledgements),
            "minRoundTripMs": minRoundTrip == .max ? -1 : (Double(minRoundTrip) / 1e4).rounded() / 100,
            "unacknowledged": unacknowledged.count,
            "allowedInFlight": allowedInFlight(),
        ]
        info["display"] = provider?.remoteDisplayDiagnostics() ?? "not open"
        if let audio = audio {
            info["audio"] = audio.diagnostics
        } else {
            info["audio"] = "off"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Helpers

    nonisolated static func now() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    private static func timer(every interval: Double, _ body: @escaping @MainActor () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        timer.setEventHandler {
            Task { @MainActor in
                body()
            }
        }
        timer.resume()
        return timer
    }
}

enum UTMRemoteDisplayError: LocalizedError {
    case notAppleVirtualMachine
    case notRunning
    case displayNotOpen
    case noPicture
    case noSupportedCodec
    case encoderUnavailable(String, OSStatus)
    case unknownScanCode(Int)
    case malformedKeys
    case notOpen

    var errorDescription: String? {
        switch self {
        case .notAppleVirtualMachine:
            return NSLocalizedString("Only the display of an Apple virtual machine can be streamed this way.", comment: "UTMRemoteDisplaySession")
        case .notRunning:
            return NSLocalizedString("The virtual machine is not running.", comment: "UTMRemoteDisplaySession")
        case .displayNotOpen:
            return NSLocalizedString("The virtual machine's display is not open on the Mac.", comment: "UTMRemoteDisplaySession")
        case .noPicture:
            return NSLocalizedString("The virtual machine's display has no picture yet.", comment: "UTMRemoteDisplaySession")
        case .noSupportedCodec:
            return NSLocalizedString("This Mac cannot encode any of the video formats the client asked for.", comment: "UTMRemoteDisplaySession")
        case .encoderUnavailable(let codec, let status):
            return String.localizedStringWithFormat(NSLocalizedString("Cannot create a hardware %@ encoder (error %d).", comment: "UTMRemoteDisplaySession"), codec, status)
        case .unknownScanCode(let scanCode):
            return String.localizedStringWithFormat(NSLocalizedString("Unknown scan code 0x%X.", comment: "UTMRemoteDisplaySession"), scanCode)
        case .malformedKeys:
            return NSLocalizedString("The keys sent do not each say whether they go down.", comment: "UTMRemoteDisplaySession")
        case .notOpen:
            return NSLocalizedString("The display is not open.", comment: "UTMRemoteDisplaySession")
        }
    }
}

// MARK: - Encoding

/// An encoded frame: NAL units each after a 4-byte big-endian length.
private struct EncodedFrame {
    let data: Data
    let isKeyframe: Bool
    let parameterSets: [Data]
    let encodedAt: UInt64

    init?(sample: CMSampleBuffer, codec: UTMRemoteDisplaySession.Codec) {
        guard let block = CMSampleBufferGetDataBuffer(sample) else {
            return nil
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else {
            return nil
        }
        self.data = data
        parameterSets = isKeyframe ? Self.parameterSets(of: sample, codec: codec) : []
        encodedAt = UTMRemoteDisplaySession.now()
    }

    private static func parameterSets(of sample: CMSampleBuffer, codec: UTMRemoteDisplaySession.Codec) -> [Data] {
        guard let format = CMSampleBufferGetFormatDescription(sample) else {
            return []
        }
        func parameterSet(_ index: Int, _ pointer: inout UnsafePointer<UInt8>?, _ size: inout Int, _ count: inout Int) -> OSStatus {
            if codec == .hevc {
                return CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            } else {
                return CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            }
        }
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        var count = 0
        guard parameterSet(0, &pointer, &size, &count) == noErr else {
            return []
        }
        var sets: [Data] = []
        for index in 0..<count {
            if parameterSet(index, &pointer, &size, &count) == noErr, let pointer = pointer {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return sets
    }
}

/// A hardware video encoder set up for interactive use: low-latency rate control, no frame
/// reordering, and keyframes only when asked for.
private final class DisplayEncoder {
    let codec: UTMRemoteDisplaySession.Codec
    let width: Int
    let height: Int
    private let session: VTCompressionSession
    private var isInvalidated = false

    init(codec: UTMRemoteDisplaySession.Codec, width: Int, height: Int, frameRate: Int, bitrate: Int) throws {
        self.codec = codec
        self.width = width
        self.height = height
        let codecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        func create(lowLatency: Bool) -> (OSStatus, VTCompressionSession?) {
            var specification: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            if lowLatency {
                specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            }
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                    width: Int32(width),
                                                    height: Int32(height),
                                                    codecType: codecType,
                                                    encoderSpecification: specification as CFDictionary,
                                                    imageBufferAttributes: nil,
                                                    compressedDataAllocator: nil,
                                                    outputCallback: nil,
                                                    refcon: nil,
                                                    compressionSessionOut: &session)
            return (status, session)
        }
        var (status, created) = create(lowLatency: true)
        if status != noErr {
            (status, created) = create(lowLatency: false)
        }
        guard status == noErr, let session = created else {
            throw UTMRemoteDisplayError.encoderUnavailable(codec.rawValue, status)
        }
        self.session = session
        // some of these are refused in low-latency mode, which manages them itself
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: frameRate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int32.max))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 3600))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit {
        invalidate()
    }

    var pixelBufferPool: CVPixelBufferPool? {
        VTCompressionSessionGetPixelBufferPool(session)
    }

    func setBitrate(_ bitrate: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
    }

    /// Calls `completion` once, on the encoder's thread, with nil when the frame was dropped.
    func encode(_ buffer: CVPixelBuffer, time: UInt64, forceKeyframe: Bool, completion: @escaping (EncodedFrame?) -> Void) {
        let timestamp = CMTime(value: CMTimeValue(time / 1000), timescale: 1_000_000)
        let properties: CFDictionary? = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let codec = codec
        var isCompleted = false
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: timestamp, duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { status, _, sample in
            isCompleted = true
            completion(status == noErr ? sample.flatMap { EncodedFrame(sample: $0, codec: codec) } : nil)
        }
        if status != noErr && !isCompleted {
            completion(nil)
        }
    }

    func invalidate() {
        guard !isInvalidated else {
            return
        }
        isInvalidated = true
        VTCompressionSessionInvalidate(session)
    }
}
