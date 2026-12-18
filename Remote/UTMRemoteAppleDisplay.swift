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
/// Frames are decoded in hardware by a sample buffer display layer, in frame order. Continuous pointer
/// moves and scrolls pipeline up to a small bounded window and coalesce excess steps once full, while
/// clicks, keys and clipboard actions go back to the Mac in strict causal order.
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

    private static let registryLock = NSLock()
    private static var registry: [UUID: UTMRemoteAppleDisplay] = [:]
    private static let codecs = ["hevc", "h264"]
    /// How many out-of-order frames may wait before a missing one triggers a keyframe request.
    private static let maximumPendingFrames = 24
    /// How long the picture has to come back before the user is offered to connect again.
    private static let recoveryTimeout: UInt64 = 16 * NSEC_PER_SEC
    private static let pictureContext = CIContext()

    /// Frame rates and bitrates this device can ask for. A bitrate of 0 lets the Mac adapt it to the link.
    static let frameRates = [10, 15, 30, 60]
    static let bitrates = [0, 2_000_000, 5_000_000, 10_000_000, 20_000_000]
    /// Where the choices are kept.
    static let frameRateKey = "RemoteDisplayFrameRate"
    static let bitrateKey = "RemoteDisplayBitrate"
    /// How long the Mac has to send what a copy copied, which waits for the virtual machine.
    private static let copyTimeout: UInt64 = 10 * NSEC_PER_SEC
    /// Scan codes of the modifier keys, the Command keys among them, and the keys that copy and paste with Command.
    private static let modifierScanCodes: Set<Int> = [0x1D, 0xE01D, 0x2A, 0x36, 0x38, 0xE038, 0xE05B, 0xE05C]
    private static let commandScanCodes: Set<Int> = [0xE05B, 0xE05C]
    private static let copyScanCode = 0x2E
    private static let pasteScanCode = 0x2F
    /// Caps Lock, which toggles: `KeyTapper` only ever taps it.
    private static let capsLockScanCode = 0x3A

    /// What a copy or a paste did, for the user to see; `number` tells two of the same apart.
    struct ClipboardNote: Equatable {
        let number: Int
        let text: String
        let isFailure: Bool
    }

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
    private var _input: UTMRemoteInputSender
    /// Turns presses into taps, and repeats a held key here: see `KeyTapper`.
    private lazy var keyTapper = KeyTapper(modifiers: Self.modifierScanCodes, toggles: [Self.capsLockScanCode]) { [weak self] keys in
        self?.input.send(.keys(keys))
    } isSending: { [weak self] in
        self?.input.hasQueuedKeys ?? false
    }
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
    /// Whether text can be copied and pasted through the Mac's clipboard. Command-C and Command-V do, then.
    @MainActor @Published private(set) var canShareClipboard = false
    /// Whether this virtual machine is running in FlClash network mode on the Mac.
    @MainActor @Published private(set) var usesFlClash = false
    /// What the latest copy or paste did.
    @MainActor @Published private(set) var clipboardNote: ClipboardNote?
    @MainActor private var clipboardNotes = 0
    @MainActor private var copies = 0
    /// The copy that waits for its text from the Mac.
    @MainActor private var pendingCopy: Int?
    /// This device's clipboard as it was when the virtual machine's last had the same text; nil before.
    @MainActor private var syncedChangeCount: Int?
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
    @MainActor private var isPausedForBackground = false
    @MainActor private var isClosed = false
    @MainActor private var streamGeneration: UInt64 = 0
    private let streamWatermarkLock = NSLock()
    private var watermarkConnectionID: ObjectIdentifier
    private var openingStreams = 0
    private var latestOpenAttemptID: UInt64 = 0
    private var isLatestOpenInFlight = false
    private var latestOpenAcceptedWatermark: UInt64?
    private var activeStreamWatermark: UInt64 = 0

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
    private var lastKeyframeRetryTime: UInt64 = 0
    /// Set while the picture comes back, until a frame is shown again.
    private var isAwaitingPicture = false

    // keyboard shortcuts, under `shortcutLock`, as `key(_:isDown:)` is not isolated to the main actor
    private let shortcutLock = NSLock()
    private var isClipboardShortcutEnabled = false
    private var heldModifiers: Set<Int> = []
    /// Keys whose press went to the clipboard, so that their release does not go to the virtual machine.
    private var clipboardKeys: Set<Int> = []

    /// When the latest frame arrived, or the stream was asked for: the Mac sends a frame at least once a second while
    /// the virtual machine runs. On a clock that keeps counting while the device sleeps.
    private let frameTimeLock = NSLock()
    private var lastFrameTime: UInt64 = 0

    /// The connection to the Mac.
    var server: UTMRemoteClient.Remote {
        connectionLock.lock()
        defer {
            connectionLock.unlock()
        }
        return _server
    }

    private var input: UTMRemoteInputSender {
        connectionLock.lock()
        defer {
            connectionLock.unlock()
        }
        return _input
    }

    init(id: UUID, name: String, server: UTMRemoteClient.Remote, usesFlClash: Bool = false) {
        self.id = id
        self.name = name
        self._server = server
        self.watermarkConnectionID = ObjectIdentifier(server)
        self._input = UTMRemoteInputSender(id: id, server: server, traffic: traffic)
        self._isRelayed = Published(initialValue: server.isRelayed)
        self._usesFlClash = Published(initialValue: usesFlClash)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    @MainActor
    private static var preferredMaxDisplaySize: (width: Int, height: Int) {
        #if os(iOS)
        let bounds = UIScreen.main.nativeBounds
        let maxSide = max(Int(bounds.width.rounded(.up)), Int(bounds.height.rounded(.up)))
        return maxSide > 0 ? (maxSide, maxSide) : (0, 0)
        #else
        return (0, 0)
        #endif
    }

    /// Opens the stream, on `server` when given: a connection made again since the display was created replaces the
    /// one it was created with.
    @MainActor
    func open(on server: UTMRemoteClient.Remote? = nil, frameRate: Int, bitrate: Int) async throws {
        guard !isClosed else {
            throw UTMRemoteClient.ClientError.connectionClosed
        }
        if let server = server, server !== self.server {
            replaceConnection(with: server)
            isRelayed = server.isRelayed
        }
        if Self.isInBackground {
            self.frameRate = frameRate
            self.bitrate = bitrate
            isOpen = true
            isPausedForBackground = true
            return
        }
        isPausedForBackground = false
        streamGeneration &+= 1
        let generation = streamGeneration
        let targetServer = self.server
        register()
        resetFrameTimer()
        let maxSize = Self.preferredMaxDisplaySize
        let openAttempt = beginOpeningStream(on: targetServer)
        do {
            let waitOpen = try targetServer.enqueueOpenDisplay(
                id: id,
                codecs: Self.codecs,
                maxWidth: maxSize.width,
                maxHeight: maxSize.height,
                frameRate: frameRate,
                bitrate: bitrate > 0 ? bitrate : nil,
                onReplySequence: { [weak self] seq in
                    self?.recordAcceptedStreamSequence(seq, connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
                }
            )
            let (reply, _) = try await waitOpen()
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
            guard !isClosed, !isPausedForBackground, generation == streamGeneration, targetServer === self.server else {
                if (isClosed || isPausedForBackground), closedReason == nil, targetServer === self.server, canSendCloseDisplayForVM, let waitClose = try? targetServer.enqueueCloseDisplay(id: id) {
                    Task {
                        try? await UTMRemoteClient.withDeadline(2) {
                            try await waitClose()
                        }
                    }
                }
                return
            }
            self.frameRate = frameRate
            self.bitrate = bitrate
            let needsFallbackKeyframe = queue.sync { () -> Bool in
                codec = reply.codec
                return expectedFrame > 0 && formatDescription == nil
            }
            size = CGSize(width: reply.width, height: reply.height)
            setCanShareClipboard(reply.canShareClipboard)
            if let usesFlClash = reply.usesFlClash {
                self.usesFlClash = usesFlClash
            }
            isOpen = true
            traffic.start()
            startTimingRoundTrips()
            // Sync fixed bitrate for older servers without forcing a duplicate IDR keyframe unless Frame 0 failed to decode.
            if needsFallbackKeyframe || bitrate > 0 {
                syncStreamConfiguration(isKeyframeRequested: needsFallbackKeyframe, bitrate: bitrate > 0 ? bitrate : nil)
            }
        } catch {
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
            if generation == streamGeneration {
                _ = unregister()
            }
            throw error
        }
    }

    /// Asks for another frame rate. The Mac takes one only when a display opens, so the stream opens again.
    @MainActor
    func setFrameRate(_ frameRate: Int) async {
        guard isOpen, !isClosed, !isPausedForBackground, frameRate != self.frameRate else {
            return
        }
        streamGeneration &+= 1
        let generation = streamGeneration
        let targetServer = server
        resetFrameTimer()
        expectNewStream()
        let maxSize = Self.preferredMaxDisplaySize
        let openAttempt = beginOpeningStream(on: targetServer)
        do {
            let waitOpen = try targetServer.enqueueOpenDisplay(
                id: id,
                codecs: Self.codecs,
                maxWidth: maxSize.width,
                maxHeight: maxSize.height,
                frameRate: frameRate,
                bitrate: bitrate > 0 ? bitrate : nil,
                onReplySequence: { [weak self] seq in
                    self?.recordAcceptedStreamSequence(seq, connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
                }
            )
            let (reply, _) = try await waitOpen()
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
            guard isOpen, !isClosed, !isPausedForBackground, generation == streamGeneration, targetServer === self.server else {
                if (!isOpen || isClosed || isPausedForBackground), closedReason == nil, targetServer === self.server, canSendCloseDisplayForVM, let waitClose = try? targetServer.enqueueCloseDisplay(id: id) {
                    Task {
                        try? await UTMRemoteClient.withDeadline(2) {
                            try await waitClose()
                        }
                    }
                }
                return
            }
            self.frameRate = frameRate
            let needsFallbackKeyframe = queue.sync { () -> Bool in
                codec = reply.codec
                return !isStartingOver && expectedFrame > 0 && self.formatDescription == nil
            }
            size = CGSize(width: reply.width, height: reply.height)
            setCanShareClipboard(reply.canShareClipboard)
            if let usesFlClash = reply.usesFlClash {
                self.usesFlClash = usesFlClash
            }
            if needsFallbackKeyframe || bitrate > 0 {
                syncStreamConfiguration(isKeyframeRequested: needsFallbackKeyframe, bitrate: bitrate > 0 ? bitrate : nil)
            }
            if isAudioEnabled {
                setAudioEnabled(true)
            }
        } catch PeerError.errorMessage(let message) {
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
            if generation == streamGeneration {
                applyServerClose(reason: message)
            }
        } catch {
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
            if generation == streamGeneration, isOpen, !isClosed {
                self.frameRate = frameRate
            }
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
                let answered = (try? await UTMRemoteClient.withDeadline(5) {
                    try await server.listVirtualMachines()
                }) != nil
                if answered {
                    traffic.didMeasureRoundTrip(DispatchTime.now().uptimeNanoseconds - start)
                    traffic.didSend(UTMRemoteTrafficMeter.framing + 8)
                    traffic.didReceive(UTMRemoteTrafficMeter.framing + 64, isStreamTraffic: false)
                } else {
                    // no answer: an old round trip would only mislead
                    traffic.didLoseRoundTrip()
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// Seconds since the latest frame arrived, or since the stream was asked for.
    var secondsSinceLastFrame: Double {
        frameTimeLock.lock()
        let lastFrameTime = lastFrameTime
        frameTimeLock.unlock()
        return Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) &- lastFrameTime) / 1e9
    }

    /// A frame arrived, or the stream was asked for: frames are due from now on.
    private func resetFrameTimer() {
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        frameTimeLock.lock()
        lastFrameTime = now
        frameTimeLock.unlock()
    }

    /// Turns the sound on or off. The Mac sends sound only to a client that asks for it.
    @MainActor
    func setAudioEnabled(_ isEnabled: Bool) {
        isAudioEnabled = isEnabled
        audioUnavailableReason = nil
        if isEnabled && !isPausedForBackground && !isClosed {
            audioPlayer.enable()
        } else {
            audioPlayer.stop()
        }
        guard isOpen, !isPausedForBackground, !isClosed, canSendCloseDisplayForVM else {
            return
        }
        let targetServer = server
        let generation = streamGeneration
        guard let waitAudio = try? targetServer.enqueueConfigureDisplayAudio(id: id, isEnabled: isEnabled) else {
            return
        }
        Task { @MainActor in
            let reason: String?
            do {
                reason = try await waitAudio()
            } catch {
                reason = isEnabled ? error.localizedDescription : nil
            }
            if isOpen, !isPausedForBackground, !isClosed,
               generation == streamGeneration, self.server === targetServer,
               isAudioEnabled == isEnabled {
                audioUnavailableReason = reason
            }
        }
    }

    /// Asks for another bitrate: 0 lets the Mac adapt it to the link again.
    @MainActor
    func setBitrate(_ bitrate: Int) {
        guard isOpen, !isClosed, bitrate != self.bitrate else {
            return
        }
        self.bitrate = bitrate
        guard !isPausedForBackground, canSendCloseDisplayForVM,
              let waitConfig = try? server.enqueueConfigureDisplay(id: id, isKeyframeRequested: false, bitrate: bitrate) else {
            return
        }
        Task {
            _ = try? await waitConfig()
        }
    }

    // MARK: - Clipboard

    /// Takes what an opened stream allows. A new stream starts with no key held on the virtual machine, so none
    /// counts as held for the shortcuts either.
    @MainActor
    private func setCanShareClipboard(_ canShareClipboard: Bool?) {
        self.canShareClipboard = canShareClipboard ?? false
        shortcutLock.lock()
        isClipboardShortcutEnabled = self.canShareClipboard
        heldModifiers.removeAll()
        clipboardKeys.removeAll()
        shortcutLock.unlock()
    }

    /// Copies the selection in the virtual machine to this device's clipboard.
    @MainActor
    func copyToDevice() {
        copies += 1
        let copy = copies
        pendingCopy = copy
        input.send(.copy { [weak self] reason in
            if let reason = reason {
                Task { @MainActor in
                    self?.finishCopy(copy, text: nil, reason: reason)
                }
            }
        })
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.copyTimeout)
            self?.finishCopy(copy, text: nil, reason: NSLocalizedString("The Mac did not answer in time.", comment: "UTMRemoteAppleDisplay"))
        }
    }

    /// The Mac sent what the virtual machine copied.
    func didCopy(text: String?, unavailableReason: String?) {
        Task { @MainActor in
            if let copy = pendingCopy {
                finishCopy(copy, text: text, reason: unavailableReason)
            }
        }
    }

    @MainActor
    private func finishCopy(_ copy: Int, text: String?, reason: String?) {
        guard pendingCopy == copy else {
            return
        }
        pendingCopy = nil
        if let text = text {
            deviceClipboardText = text
            syncedChangeCount = deviceClipboardChangeCount
            note(NSLocalizedString("Copied from the virtual machine.", comment: "UTMRemoteAppleDisplay"), isFailure: false)
        } else {
            note(reason ?? NSLocalizedString("The Mac did not answer in time.", comment: "UTMRemoteAppleDisplay"), isFailure: true)
        }
    }

    /// Pastes in the virtual machine. This device's text goes to its clipboard first when this device's changed
    /// since they last had the same text; otherwise the virtual machine pastes its own.
    @MainActor
    func pasteFromDevice() {
        let changeCount = deviceClipboardChangeCount
        let text = changeCount != syncedChangeCount ? deviceClipboardText : nil
        input.send(.paste(text, pastes: true) { [weak self] reason in
            Task { @MainActor in
                if let reason = reason {
                    self?.note(reason, isFailure: true)
                } else if text != nil {
                    self?.syncedChangeCount = changeCount
                }
            }
        })
    }

    @MainActor
    private func note(_ text: String, isFailure: Bool) {
        clipboardNotes += 1
        clipboardNote = ClipboardNote(number: clipboardNotes, text: text, isFailure: isFailure)
    }

    #if os(macOS)
    private var deviceClipboardChangeCount: Int {
        NSPasteboard.general.changeCount
    }

    private var deviceClipboardText: String? {
        get {
            NSPasteboard.general.string(forType: .string)
        }
        set {
            NSPasteboard.general.clearContents()
            if let text = newValue {
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }
    #else
    private var deviceClipboardChangeCount: Int {
        UIPasteboard.general.changeCount
    }

    private var deviceClipboardText: String? {
        get {
            UIPasteboard.general.string
        }
        set {
            UIPasteboard.general.string = newValue
        }
    }
    #endif

    private enum ClipboardShortcut {
        case copy
        case paste
        /// The release of a key whose press was a shortcut.
        case done
    }

    /// Takes Command-C and Command-V, with no other modifier held, for the clipboard while it is shared.
    private func clipboardShortcut(for scanCode: Int, isDown: Bool) -> ClipboardShortcut? {
        shortcutLock.lock()
        defer {
            shortcutLock.unlock()
        }
        if Self.modifierScanCodes.contains(scanCode) {
            if isDown {
                heldModifiers.insert(scanCode)
            } else {
                heldModifiers.remove(scanCode)
            }
            return nil
        }
        guard isDown else {
            return clipboardKeys.remove(scanCode) != nil ? .done : nil
        }
        guard isClipboardShortcutEnabled, !heldModifiers.isEmpty, heldModifiers.isSubset(of: Self.commandScanCodes),
              scanCode == Self.copyScanCode || scanCode == Self.pasteScanCode else {
            return nil
        }
        clipboardKeys.insert(scanCode)
        return scanCode == Self.copyScanCode ? .copy : .paste
    }

    @MainActor
    func close() {
        guard !isClosed else {
            return
        }
        let wasOpenOrOpening = isOpen || isOpeningStream
        isClosed = true
        isOpen = false
        isPausedForBackground = false
        streamGeneration &+= 1
        stopKeyRepeat()
        endRecovery()
        traffic.stop()
        roundTripTask?.cancel()
        audioPlayer.stop()
        setCanShareClipboard(false)
        let ownedRegistry = unregister()
        input.close()
        if wasOpenOrOpening, (ownedRegistry || Self.display(for: id) == nil), let waitClose = try? server.enqueueCloseDisplay(id: id) {
            Task {
                try? await waitClose()
            }
        }
    }

    /// Whether an open display returned from background pause still needs its remote stream started.
    @MainActor
    var needsForegroundStreamResume: Bool {
        isOpen && !isClosed && !isPausedForBackground && !isOpeningStream && Self.display(for: id) !== self
    }

    /// Pauses streaming while the iOS app is in the background so the Mac immediately stops encoding and releases
    /// its audio tap (unmuting the Mac), while keeping `isOpen` true so returning to the foreground reopens cleanly.
    @MainActor
    func pauseForBackground() {
        guard (isOpen || isOpeningStream), !isClosed else {
            return
        }
        let wasAlreadyPaused = isPausedForBackground
        let hadInFlightOpen = isOpeningStream
        isOpen = true
        isPausedForBackground = true
        streamGeneration &+= 1
        stopKeyRepeat()
        roundTripTask?.cancel()
        roundTripTask = nil
        traffic.stop()
        audioPlayer.stop()
        let ownedRegistry = unregister()
        input.close()
        connectionLock.lock()
        _input = UTMRemoteInputSender(id: id, server: _server, traffic: traffic)
        connectionLock.unlock()
        if !wasAlreadyPaused, (ownedRegistry || (hadInFlightOpen && Self.display(for: id) == nil)),
           let waitClose = try? server.enqueueCloseDisplay(id: id) {
            Task {
                try? await UTMRemoteClient.withDeadline(2) {
                    try await waitClose()
                }
            }
        }
    }

    // MARK: - Coming back

    /// Clears the background pause flag once the app is active in the foreground again so an in-flight reconnect
    /// finishing afterwards may reopen the stream.
    @MainActor
    func prepareForForeground() {
        guard !Self.isInBackground else {
            return
        }
        isPausedForBackground = false
    }

    /// Resumes streaming when the app returns to the foreground.
    @MainActor
    func resumeFromBackground(on server: UTMRemoteClient.Remote, timeout seconds: Double) async throws {
        guard isOpen, !isClosed, !Self.isInBackground else {
            return
        }
        let neededResume = isPausedForBackground || Self.display(for: id) !== self || server !== self.server
        isPausedForBackground = false
        guard neededResume else {
            return
        }
        try await reopen(on: server, timeout: seconds)
    }

    /// Opens the stream again on `server`: after the background, so that it starts from a keyframe
    /// whatever happened to it meanwhile, or on a connection made again. The Mac replaces the stream it
    /// had and numbers the new one's frames from 0. When the Mac answers that it cannot, as when the
    /// virtual machine stopped, the display closes with its reason.
    /// - Throws: When the Mac does not answer within `seconds`, or the connection fails: it is gone.
    @MainActor
    func reopen(on server: UTMRemoteClient.Remote, timeout seconds: Double) async throws {
        guard isOpen, !isClosed else {
            return
        }
        if isPausedForBackground || Self.isInBackground {
            isPausedForBackground = true
            if server !== self.server {
                replaceConnection(with: server)
                isRelayed = server.isRelayed
            }
            return
        }
        streamGeneration &+= 1
        let generation = streamGeneration
        stopKeyRepeat()
        if server !== self.server {
            replaceConnection(with: server)
            isRelayed = server.isRelayed
        }
        register()
        resetFrameTimer()
        expectNewStream()
        let id = id
        let frameRate = frameRate
        let bitrate = bitrate
        let maxSize = Self.preferredMaxDisplaySize
        let reply: UTMRemoteMessageServer.OpenDisplay.Reply
        let openAttempt = beginOpeningStream(on: server)
        do {
            let waitOpen = try server.enqueueOpenDisplay(
                id: id,
                codecs: Self.codecs,
                maxWidth: maxSize.width,
                maxHeight: maxSize.height,
                frameRate: frameRate,
                bitrate: bitrate > 0 ? bitrate : nil,
                onReplySequence: { [weak self] seq in
                    self?.recordAcceptedStreamSequence(seq, connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
                }
            )
            reply = try await UTMRemoteClient.withDeadline(seconds) {
                try await waitOpen().reply
            }
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
        } catch PeerError.errorMessage(let message) {
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
            if generation == streamGeneration {
                applyServerClose(reason: message)
            }
            return
        } catch {
            endOpeningStream(connectionID: openAttempt.connectionID, attemptID: openAttempt.attemptID)
            throw error
        }
        guard isOpen, !isClosed, !isPausedForBackground, generation == streamGeneration, server === self.server else {
            // closed, paused for background, or opened again meanwhile
            if (!isOpen || isClosed || isPausedForBackground), closedReason == nil, server === self.server, canSendCloseDisplayForVM, let waitClose = try? server.enqueueCloseDisplay(id: id) {
                Task {
                    try? await UTMRemoteClient.withDeadline(2) {
                        try await waitClose()
                    }
                }
            }
            return
        }
        let needsFallbackKeyframe = queue.sync { () -> Bool in
            self.codec = reply.codec
            return !self.isStartingOver && self.expectedFrame > 0 && self.formatDescription == nil
        }
        size = CGSize(width: reply.width, height: reply.height)
        setCanShareClipboard(reply.canShareClipboard)
        if let usesFlClash = reply.usesFlClash {
            self.usesFlClash = usesFlClash
        }
        traffic.start()
        startTimingRoundTrips()
        if needsFallbackKeyframe || bitrate > 0 {
            syncStreamConfiguration(isKeyframeRequested: needsFallbackKeyframe, bitrate: bitrate > 0 ? bitrate : nil)
        }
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
        if #available(iOS 17.4, macOS 14.4, visionOS 1.1, *) {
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
    @MainActor
    private func replaceConnection(with server: UTMRemoteClient.Remote) {
        connectionLock.lock()
        let oldInput = _input
        _server = server
        _input = UTMRemoteInputSender(id: id, server: server, traffic: traffic)
        connectionLock.unlock()
        oldInput.close()
        resetStreamWatermark(for: server)
        // a key held across the old connection no longer repeats; pressed again, it does
        stopKeyRepeat()
    }

    private var isOpeningStream: Bool {
        streamWatermarkLock.lock()
        defer {
            streamWatermarkLock.unlock()
        }
        return openingStreams > 0
    }

    private func beginOpeningStream(on targetServer: UTMRemoteClient.Remote) -> (connectionID: ObjectIdentifier, attemptID: UInt64) {
        let connectionID = ObjectIdentifier(targetServer)
        streamWatermarkLock.lock()
        if watermarkConnectionID != connectionID {
            watermarkConnectionID = connectionID
            openingStreams = 0
            latestOpenAcceptedWatermark = nil
            activeStreamWatermark = 0
        }
        openingStreams += 1
        latestOpenAttemptID &+= 1
        let attemptID = latestOpenAttemptID
        isLatestOpenInFlight = true
        latestOpenAcceptedWatermark = nil
        streamWatermarkLock.unlock()
        return (connectionID, attemptID)
    }

    private func recordAcceptedStreamSequence(_ sequence: UInt64, connectionID: ObjectIdentifier, attemptID: UInt64) {
        streamWatermarkLock.lock()
        defer {
            streamWatermarkLock.unlock()
        }
        guard connectionID == watermarkConnectionID else {
            return
        }
        if sequence > activeStreamWatermark {
            activeStreamWatermark = sequence
        }
        if attemptID == latestOpenAttemptID {
            latestOpenAcceptedWatermark = sequence
        }
    }

    private func endOpeningStream(connectionID: ObjectIdentifier, attemptID: UInt64) {
        streamWatermarkLock.lock()
        defer {
            streamWatermarkLock.unlock()
        }
        guard connectionID == watermarkConnectionID else {
            return
        }
        openingStreams = max(0, openingStreams - 1)
        if attemptID == latestOpenAttemptID {
            isLatestOpenInFlight = false
        }
    }

    private func resetStreamWatermark(for newServer: UTMRemoteClient.Remote) {
        let connectionID = ObjectIdentifier(newServer)
        streamWatermarkLock.lock()
        watermarkConnectionID = connectionID
        openingStreams = 0
        latestOpenAttemptID &+= 1
        isLatestOpenInFlight = false
        latestOpenAcceptedWatermark = nil
        activeStreamWatermark = 0
        streamWatermarkLock.unlock()
    }

    private func shouldIgnoreDidClose(from sourceServer: UTMRemoteClient.Remote?, orderedSequence: UInt64) -> Bool {
        if let sourceServer = sourceServer, sourceServer !== self.server {
            return true
        }
        let sourceConnectionID = sourceServer.map(ObjectIdentifier.init)
        streamWatermarkLock.lock()
        defer {
            streamWatermarkLock.unlock()
        }
        if let sourceConnectionID = sourceConnectionID, sourceConnectionID != watermarkConnectionID {
            return true
        }
        if isLatestOpenInFlight && latestOpenAcceptedWatermark == nil {
            return true
        }
        if orderedSequence > 0 && activeStreamWatermark > 0 && orderedSequence < activeStreamWatermark {
            return true
        }
        return false
    }

    private var canSendCloseDisplayForVM: Bool {
        guard let current = Self.display(for: id) else {
            return true
        }
        return current === self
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
            self.codec = ""
            self.formatDescription = nil
            self.pendingFrames.removeAll()
            self.lateFrames = 0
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

    private func register() {
        Self.registryLock.lock()
        Self.registry[id] = self
        Self.registryLock.unlock()
    }

    @discardableResult
    private func unregister() -> Bool {
        Self.registryLock.lock()
        defer {
            Self.registryLock.unlock()
        }
        if Self.registry[id] === self {
            Self.registry.removeValue(forKey: id)
            return true
        }
        return false
    }

    // MARK: - From the Mac

    func receiveAudio(_ audio: UTMRemoteMessageClient.DisplayAudio.Request, from sourceServer: UTMRemoteClient.Remote? = nil) {
        // the packets, their framing and the rest of the message in; the empty reply out
        traffic.didReceive(audio.packets.reduce(0) { $0 + $1.count + 8 } + audio.magicCookie.count + 48 + UTMRemoteTrafficMeter.framing)
        traffic.didSend(UTMRemoteTrafficMeter.framing)
        guard !audio.packets.isEmpty else {
            Task { @MainActor [weak self] in
                self?.recoverAudioAfterServerStall(from: sourceServer)
            }
            return
        }
        audioPlayer.play(packets: audio.packets, sequence: audio.sequence, sampleRate: audio.sampleRate, channels: audio.channels, magicCookie: audio.magicCookie)
    }

    @MainActor
    private func recoverAudioAfterServerStall(from sourceServer: UTMRemoteClient.Remote?) {
        if let sourceServer = sourceServer, sourceServer !== server {
            return
        }
        guard isOpen, !isClosed, !isPausedForBackground, !Self.isInBackground,
              isAudioEnabled, Self.display(for: id) === self else {
            audioPlayer.stop()
            return
        }
        setAudioEnabled(true)
    }

    func receive(_ frame: Frame) {
        if frame.isKeyframe {
            resetFrameTimer()
        }
        // the frame's fixed layout and its framing in; the empty reply that acknowledges it out
        traffic.didReceive(frame.data.count + frame.parameterSets.reduce(0) { $0 + $1.count + 2 } + 35 + UTMRemoteTrafficMeter.framing)
        traffic.didSend(UTMRemoteTrafficMeter.framing)
        queue.async {
            self.reorder(frame)
        }
    }

    func formatDidChange(codec: String, width: Int, height: Int) {
        queue.async {
            if self.codec == codec, let format = self.formatDescription {
                let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                if Int(dimensions.width) == width && Int(dimensions.height) == height {
                    return
                }
            }
            self.codec = codec
            self.formatDescription = nil
            self.needsKeyframe = true
            self.lastKeyframeRetryTime = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        }
        Task { @MainActor in
            size = CGSize(width: width, height: height)
        }
    }

    func didClose(reason: String, from sourceServer: UTMRemoteClient.Remote? = nil, orderedSequence: UInt64 = 0) {
        if shouldIgnoreDidClose(from: sourceServer, orderedSequence: orderedSequence) {
            return
        }
        audioPlayer.stop()
        Task { @MainActor in
            guard !self.shouldIgnoreDidClose(from: sourceServer, orderedSequence: orderedSequence) else {
                return
            }
            self.applyServerClose(reason: reason)
        }
    }

    @MainActor
    private func applyServerClose(reason: String) {
        isClosed = true
        isOpen = false
        isPausedForBackground = false
        streamGeneration &+= 1
        stopKeyRepeat()
        endRecovery()
        traffic.stop()
        roundTripTask?.cancel()
        audioPlayer.stop()
        setCanShareClipboard(false)
        _ = unregister()
        input.close()
        closedReason = reason
    }

    // MARK: - Decoding

    /// Frames may arrive out of order: they are shown by number.
    private func reorder(_ frame: Frame) {
        if isStartingOver || (frame.isKeyframe && frame.frameNumber == 0 && expectedFrame > 0) {
            // frames of the stream it replaced can still come: the new one starts at a keyframe
            guard frame.isKeyframe else {
                return
            }
            isStartingOver = false
            expectedFrame = frame.frameNumber
            pendingFrames.removeAll()
            lateFrames = 0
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
        if pendingFrames.count > Self.maximumPendingFrames,
           pendingFrames[expectedFrame] == nil,
           let next = pendingFrames.keys.min(by: { $0 &- expectedFrame < $1 &- expectedFrame }) {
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
            let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
            if now &- lastKeyframeRetryTime >= 1_000_000_000 {
                lastKeyframeRetryTime = now
                requestKeyframe()
            }
            return
        }
        needsKeyframe = false
        if layer.status == .failed {
            layer.flush()
            needsKeyframe = true
            lastKeyframeRetryTime = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
            requestKeyframe()
            return
        }
        guard let sample = Self.sampleBuffer(data: frame.data, format: format) else {
            return
        }
        resetFrameTimer()
        layer.enqueue(sample)
        if isAwaitingPicture {
            isAwaitingPicture = false
            Task { @MainActor in
                pictureDidComeBack()
            }
        }
    }

    private func requestKeyframe(bitrate: Int? = nil) {
        Task { @MainActor [weak self] in
            self?.syncStreamConfiguration(isKeyframeRequested: true, bitrate: bitrate)
        }
    }

    @MainActor
    private func syncStreamConfiguration(isKeyframeRequested: Bool, bitrate: Int?) {
        guard isOpen, !isPausedForBackground, !isClosed, canSendCloseDisplayForVM,
              let waitConfig = try? server.enqueueConfigureDisplay(id: id, isKeyframeRequested: isKeyframeRequested, bitrate: bitrate) else {
            return
        }
        Task {
            _ = try? await waitConfig()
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
        func createHEVC() -> CMVideoFormatDescription? {
            var format: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            return status == noErr ? format : nil
        }
        func createH264() -> CMVideoFormatDescription? {
            var format: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            return status == noErr ? format : nil
        }
        switch codec {
        case "hevc":
            return createHEVC()
        case "h264":
            return createH264()
        default:
            // Frame 0 can arrive before OpenDisplay.Reply names the codec: HEVC keyframes carry VPS/SPS/PPS (>= 3 sets).
            return parameterSets.count >= 3 ? (createHEVC() ?? createH264()) : (createH264() ?? createHEVC())
        }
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
        switch clipboardShortcut(for: scanCode, isDown: isDown) {
        case .none:
            keyTapper.key(scanCode, isDown: isDown)
        case .copy:
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    copyToDevice()
                }
            } else {
                Task { @MainActor in
                    copyToDevice()
                }
            }
        case .paste:
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    pasteFromDevice()
                }
            } else {
                Task { @MainActor in
                    pasteFromDevice()
                }
            }
        case .done:
            break
        }
    }

    /// Stops repeating a held key, whose release may never come: when the app leaves the foreground, say, or a
    /// touch on the keyboard is cancelled.
    @MainActor
    func stopKeyRepeat() {
        keyTapper.reset()
    }

    func type(_ text: String) {
        input.send(.text(text))
    }
}

protocol UTMRemoteInputTransport: AnyObject, Sendable {
    var supportsDisplayKeySequences: Bool { get }
    func enqueueDisplayPointer(id: UUID, sequence: UInt32, x: Double, y: Double, buttons: Int) throws -> @Sendable () async throws -> Void
    func enqueueDisplayScroll(id: UUID, deltaX: Double, deltaY: Double, isLines: Bool) throws -> @Sendable () async throws -> Void
    func sendDisplayKey(id: UUID, scanCode: Int, isDown: Bool) async throws
    func sendDisplayKeys(id: UUID, keys: [(scanCode: Int, isDown: Bool)]) async throws
    func sendDisplayText(id: UUID, text: String) async throws
    func pasteDisplayClipboard(id: UUID, text: String?, pastes: Bool) async throws -> String?
    func copyDisplayClipboard(id: UUID) async throws -> String?
}

/// Sends input in the order it is queued. Pointer moves and scroll deltas are pipelined up to a
/// bounded in-flight window so high-RTT links (such as a relay) keep smooth 60 Hz cursor motion and
/// single-RTT clicks; once the window fills, further pure moves coalesce into the latest position and
/// scroll steps accumulate deltas instead of building a backlog. Synchronous wire enqueueing ensures
/// clicks, keys and clipboard actions still arrive on the Mac in exact causal order.
final class UTMRemoteInputSender: @unchecked Sendable {
    /// Maximum unacknowledged pointer/scroll messages allowed in flight (~416 bytes at 8 messages).
    static let maxInFlightContinuous = 8

    enum Event {
        case pointer(CGPoint, buttons: Int)
        case scroll(deltaX: Double, deltaY: Double, isLines: Bool)
        /// Keys pressed and released in order, which the Mac plays close together.
        case keys([(scanCode: Int, isDown: Bool)])
        case text(String)
        /// Text for the virtual machine's clipboard, or nil, and whether it pastes; the reply gets why it does not.
        case paste(String?, pastes: Bool, reply: @Sendable (String?) -> Void)
        /// Copies; the reply gets why it does not.
        case copy(reply: @Sendable (String?) -> Void)
    }

    private enum NextAction {
        case send(Event, isContinuous: Bool)
        case waitForSlot
        case stop
    }

    private let id: UUID
    private let server: any UTMRemoteInputTransport
    private let traffic: UTMRemoteTrafficMeter
    private let lock = NSLock()
    private var queued: [Event] = []
    /// The buttons of the latest pointer event, and those held before it. A move may replace a move
    /// still waiting, but not one that presses or releases a button: the press would move with it.
    private var buttons = 0
    private var buttonsBefore = 0
    private var isSending = false
    private var isSendingKeys = false
    private var isClosed = false
    private var inFlightContinuous = 0
    private var drainWakeup: CheckedContinuation<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var sequence: UInt32 = 0
    private var isKeyPathLogged = false

    init(id: UUID, server: any UTMRemoteInputTransport, traffic: UTMRemoteTrafficMeter) {
        self.id = id
        self.server = server
        self.traffic = traffic
    }

    func send(_ event: Event) {
        var failedPaste: ((String?) -> Void)?
        var failedCopy: ((String?) -> Void)?
        lock.lock()
        if isClosed {
            lock.unlock()
            if case .paste(_, _, let reply) = event {
                failedPaste = reply
            } else if case .copy(let reply) = event {
                failedCopy = reply
            }
            failedPaste?(UTMRemoteClient.ClientError.connectionClosed.localizedDescription)
            failedCopy?(UTMRemoteClient.ClientError.connectionClosed.localizedDescription)
            return
        }
        // a move replaces a move still waiting with the same buttons
        if case .pointer(_, let buttons) = event, case .pointer = queued.last, buttons == self.buttons, buttons == buttonsBefore {
            queued[queued.count - 1] = event
        } else if case .scroll(let deltaX, let deltaY, let isLines) = event,
                  case .scroll(let waitingX, let waitingY, let waitingLines) = queued.last,
                  isLines == waitingLines {
            // scroll steps waiting behind a full pipeline accumulate rather than trailing after the fingers lift
            queued[queued.count - 1] = .scroll(deltaX: waitingX + deltaX, deltaY: waitingY + deltaY, isLines: isLines)
        } else if case .keys(let keys) = event, case .keys(let waiting) = queued.last {
            // keys still waiting go out with these, in one message
            queued[queued.count - 1] = .keys(waiting + keys)
        } else {
            if case .pointer(_, let buttons) = event {
                buttonsBefore = self.buttons
                self.buttons = buttons
            }
            queued.append(event)
        }
        let isStarting = !isSending
        isSending = true
        let wakeup = isStarting ? nil : drainWakeup
        if wakeup != nil {
            drainWakeup = nil
        }
        if isStarting {
            drainTask = Task {
                await drain()
            }
        }
        lock.unlock()
        wakeup?.resume()
    }

    func close() {
        lock.lock()
        isClosed = true
        let dropped = queued
        queued.removeAll()
        isSendingKeys = false
        let wakeup = drainWakeup
        drainWakeup = nil
        let task = drainTask
        drainTask = nil
        lock.unlock()
        task?.cancel()
        wakeup?.resume()
        let reason = UTMRemoteClient.ClientError.connectionClosed.localizedDescription
        for event in dropped {
            switch event {
            case .paste(_, _, let reply), .copy(let reply):
                reply(reason)
            default:
                break
            }
        }
    }

    /// Whether keys are currently in flight or waiting to be sent.
    var hasQueuedKeys: Bool {
        lock.lock()
        defer {
            lock.unlock()
        }
        if isSendingKeys {
            return true
        }
        return queued.contains { event in
            if case .keys = event {
                return true
            }
            return false
        }
    }

    private static func isContinuous(_ event: Event) -> Bool {
        switch event {
        case .pointer, .scroll:
            return true
        case .keys, .text, .paste, .copy:
            return false
        }
    }

    private func nextAction() -> NextAction {
        lock.lock()
        defer {
            lock.unlock()
        }
        guard let first = queued.first else {
            isSending = false
            return .stop
        }
        if Self.isContinuous(first) {
            guard inFlightContinuous < Self.maxInFlightContinuous else {
                return .waitForSlot
            }
            inFlightContinuous += 1
            return .send(queued.removeFirst(), isContinuous: true)
        }
        if case .keys = first {
            isSendingKeys = true
        }
        return .send(queued.removeFirst(), isContinuous: false)
    }

    private func waitForContinuousSlot() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            let stillBlocked = !isClosed
                && !queued.isEmpty
                && Self.isContinuous(queued[0])
                && inFlightContinuous >= Self.maxInFlightContinuous
            if stillBlocked {
                drainWakeup = continuation
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
        }
    }

    private func continuousDidFinish() {
        lock.lock()
        inFlightContinuous = max(0, inFlightContinuous - 1)
        let wakeup = drainWakeup
        drainWakeup = nil
        lock.unlock()
        wakeup?.resume()
    }

    private func keysDidFinish() {
        lock.lock()
        isSendingKeys = false
        lock.unlock()
    }

    private func drain() async {
        while true {
            switch nextAction() {
            case .stop:
                return
            case .waitForSlot:
                await waitForContinuousSlot()
            case .send(let event, let isContinuous):
                traffic.didSend(Self.size(of: event))
                let start = DispatchTime.now().uptimeNanoseconds
                if isContinuous {
                    do {
                        let waitAck: @Sendable () async throws -> Void
                        switch event {
                        case .pointer(let point, let buttons):
                            sequence &+= 1
                            waitAck = try server.enqueueDisplayPointer(id: id, sequence: sequence, x: Double(point.x), y: Double(point.y), buttons: buttons)
                        case .scroll(let deltaX, let deltaY, let isLines):
                            waitAck = try server.enqueueDisplayScroll(id: id, deltaX: deltaX, deltaY: deltaY, isLines: isLines)
                        default:
                            continuousDidFinish()
                            continue
                        }
                        let traffic = traffic
                        Task { [weak self] in
                            defer {
                                self?.continuousDidFinish()
                            }
                            do {
                                try await waitAck()
                                traffic.didMeasureRoundTrip(DispatchTime.now().uptimeNanoseconds - start)
                            } catch {
                                logger.debug("remote display input failed: \(error.localizedDescription)")
                            }
                        }
                    } catch {
                        continuousDidFinish()
                        logger.debug("remote display input failed: \(error.localizedDescription)")
                    }
                    continue
                }

                defer {
                    if case .keys = event {
                        keysDidFinish()
                    }
                }
                do {
                    switch event {
                    case .pointer, .scroll:
                        break
                    case .keys(let keys):
                        let isSequenced = server.supportsDisplayKeySequences
                        if !isKeyPathLogged {
                            isKeyPathLogged = true
                            logger.debug("remote display \(id) keys: \(isSequenced ? "sent as taps" : "one at a time, as the Mac lacks key sequences")")
                        }
                        if isSequenced {
                            try await server.sendDisplayKeys(id: id, keys: keys)
                        } else {
                            // a Mac without it would never answer, and the input after would wait for good
                            for key in keys {
                                guard !Task.isCancelled else {
                                    break
                                }
                                try await server.sendDisplayKey(id: id, scanCode: key.scanCode, isDown: key.isDown)
                            }
                        }
                    case .text(let text):
                        try await server.sendDisplayText(id: id, text: text)
                    case .paste(let text, let pastes, let reply):
                        do {
                            reply(try await server.pasteDisplayClipboard(id: id, text: text, pastes: pastes))
                        } catch {
                            reply(error.localizedDescription)
                            throw error
                        }
                    case .copy(let reply):
                        do {
                            reply(try await server.copyDisplayClipboard(id: id))
                        } catch {
                            reply(error.localizedDescription)
                            throw error
                        }
                    }
                    traffic.didMeasureRoundTrip(DispatchTime.now().uptimeNanoseconds - start)
                } catch {
                    logger.debug("remote display input failed: \(error.localizedDescription)")
                }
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
        case .keys(let keys):
            fields = keys.count * (8 + 1)
        case .text(let text):
            fields = 8 + text.utf8.count
        case .paste(let text, _, _):
            fields = 8 + 1 + (text?.utf8.count ?? 0)
        case .copy:
            fields = 8
        }
        return 16 + fields + UTMRemoteTrafficMeter.framing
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
    private var lastReceiveTime: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    private var roundTrips: [UInt64] = []
    private var timer: Timer?

    /// Seconds since any inbound stream or control bytes were recorded for this display.
    var secondsSinceLastReceive: Double {
        lock.lock()
        let lastReceiveTime = lastReceiveTime
        lock.unlock()
        return Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) &- lastReceiveTime) / 1e9
    }

    func didReceive(_ bytes: Int, isStreamTraffic: Bool = true) {
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        lock.lock()
        receivedBytes += bytes
        if isStreamTraffic {
            lastReceiveTime = now
        }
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
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        lock.lock()
        lastReceiveTime = now
        lock.unlock()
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

/// Makes how long a key is down in the virtual machine independent of the network. The virtual machine repeats a key
/// for as long as it is down there, and a release goes out only after the press before it is answered: on a slow
/// network, a key that was tapped would be down there for a round trip, and repeat.
///
/// So a key other than a modifier is sent as a tap when it is pressed: its press and release in one message, which
/// the Mac plays at once. A key still held after `repeatDelay` is repeated here, as taps, until it is released or
/// another key is pressed; a repeat waits for the keys before it to go out, so that few are left to arrive after the
/// release. Modifiers, which are held as such, go down and up as they do here. A key that toggles, as Caps Lock does,
/// is tapped when it is pressed and its release is dropped: held down, Caps Lock can switch a Mac's input source over
/// and over, and leave it where it was. Used on the main thread only.
private final class KeyTapper {
    /// How long a key is held before it repeats, and how often it repeats then.
    private static let repeatDelay: DispatchTimeInterval = .milliseconds(400)
    private static let repeatInterval: DispatchTimeInterval = .milliseconds(80)

    private let modifiers: Set<Int>
    private let toggles: Set<Int>
    private let send: ([(scanCode: Int, isDown: Bool)]) -> Void
    private let isSending: () -> Bool
    /// The key last pressed, while it is held: the one that repeats.
    private var held: Int?
    private var timer: DispatchWorkItem?

    init(modifiers: Set<Int>, toggles: Set<Int>, send: @escaping ([(scanCode: Int, isDown: Bool)]) -> Void,
         isSending: @escaping () -> Bool) {
        self.modifiers = modifiers
        self.toggles = toggles
        self.send = send
        self.isSending = isSending
    }

    func key(_ scanCode: Int, isDown: Bool) {
        guard !modifiers.contains(scanCode) else {
            send([(scanCode, isDown)])
            return
        }
        guard !toggles.contains(scanCode) else {
            if isDown {
                tap(scanCode)
            }
            return
        }
        if isDown {
            // a press of the key already held is the keyboard repeating it
            guard scanCode != held else {
                return
            }
            held = scanCode
            tap(scanCode)
            schedule(after: Self.repeatDelay)
        } else if scanCode == held {
            held = nil
            timer?.cancel()
            timer = nil
        }
        // else another key was pressed since, and this one stopped repeating then
    }

    /// Stops repeating, as when the display closes: the release of a key held may never come.
    func reset() {
        held = nil
        timer?.cancel()
        timer = nil
    }

    private func tap(_ scanCode: Int) {
        send([(scanCode, true), (scanCode, false)])
    }

    private func schedule(after delay: DispatchTimeInterval) {
        timer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.repeatKey()
        }
        timer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func repeatKey() {
        guard let scanCode = held else {
            return
        }
        if !isSending() {
            tap(scanCode)
        }
        schedule(after: Self.repeatInterval)
    }
}
