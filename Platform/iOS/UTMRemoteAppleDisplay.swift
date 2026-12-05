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
import CoreMedia
import SwiftUI
import UIKit

/// The display of an Apple virtual machine streamed by UTM on a Mac.
///
/// Frames are decoded in hardware by a sample buffer display layer, in frame order. Touches and
/// keys go back to the Mac in the order they happen, one message at a time; pointer moves made
/// while one is on its way are merged, so a slow link sends fewer moves instead of a backlog.
final class UTMRemoteAppleDisplay: ObservableObject, Identifiable {
    typealias Frame = UTMRemoteMessageClient.DisplayFrame.Request

    private static let registryLock = NSLock()
    private static var registry: [UUID: UTMRemoteAppleDisplay] = [:]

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
    private let server: UTMRemoteClient.Remote
    private let input: InputSender

    @MainActor @Published private(set) var size = CGSize.zero
    @MainActor @Published private(set) var isOpen = false
    @MainActor @Published private(set) var closedReason: String?

    // decoding, on `queue`
    private let queue = DispatchQueue(label: "UTM Remote Apple Display")
    private var codec = ""
    private var formatDescription: CMVideoFormatDescription?
    private var expectedFrame: UInt32 = 0
    private var pendingFrames: [UInt32: Frame] = [:]
    private var needsKeyframe = true

    init(id: UUID, name: String, server: UTMRemoteClient.Remote) {
        self.id = id
        self.name = name
        self.server = server
        self.input = InputSender(id: id, server: server)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    @MainActor
    func open() async throws {
        register()
        do {
            let reply = try await server.openDisplay(id: id, codecs: ["hevc", "h264"], maxWidth: 0, maxHeight: 0, frameRate: 60)
            queue.sync {
                codec = reply.codec
            }
            size = CGSize(width: reply.width, height: reply.height)
            isOpen = true
            // the first keyframe can arrive before this reply, when the codec was not known yet
            requestKeyframe()
        } catch {
            unregister()
            throw error
        }
    }

    @MainActor
    func close() {
        guard isOpen else {
            return
        }
        isOpen = false
        unregister()
        let server = server
        let id = id
        Task {
            try? await server.closeDisplay(id: id)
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

    func receive(_ frame: Frame) {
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
        Task { @MainActor in
            isOpen = false
            closedReason = reason
        }
    }

    // MARK: - Decoding

    /// Frames may arrive out of order: they are shown by number.
    private func reorder(_ frame: Frame) {
        guard frame.frameNumber &- expectedFrame < UInt32.max / 2 else {
            return // late
        }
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
    }

    private func requestKeyframe() {
        let server = server
        let id = id
        Task {
            _ = try? await server.configureDisplay(id: id, isKeyframeRequested: true)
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
        input.send(.pointer(point, buttons: buttons))
    }

    func click(at point: CGPoint, button: Int) {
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
    private let lock = NSLock()
    private var queued: [Event] = []
    private var isSending = false
    private var sequence: UInt32 = 0

    init(id: UUID, server: UTMRemoteClient.Remote) {
        self.id = id
        self.server = server
    }

    func send(_ event: Event) {
        lock.lock()
        // a move replaces a move still waiting with the same buttons
        if case .pointer(_, let buttons) = event, case .pointer(_, let lastButtons) = queued.last, buttons == lastButtons {
            queued[queued.count - 1] = event
        } else {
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
            } catch {
                logger.debug("remote display input failed: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Views

/// The display, full screen: a tap clicks, two fingers tap for a right click, a long press drags,
/// two fingers scroll, and a pointer or the keyboard work as on a Mac.
struct UTMRemoteAppleDisplayView: View {
    @ObservedObject var display: UTMRemoteAppleDisplay
    @Environment(\.presentationMode) private var presentationMode
    @State private var isKeyboardShown = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            DisplayRepresentable(display: display, isKeyboardShown: $isKeyboardShown)
                .ignoresSafeArea()
            HStack {
                Button {
                    isKeyboardShown.toggle()
                } label: {
                    Label("Keyboard", systemImage: "keyboard")
                }
                Button {
                    display.close()
                    presentationMode.wrappedValue.dismiss()
                } label: {
                    Label("Close", systemImage: "xmark.circle")
                }
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .padding(8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding()
            if let reason = display.closedReason {
                Text(reason)
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onDisappear {
            display.close()
        }
    }
}

private struct DisplayRepresentable: UIViewRepresentable {
    let display: UTMRemoteAppleDisplay
    @Binding var isKeyboardShown: Bool

    func makeUIView(context: Context) -> RemoteAppleDisplayUIView {
        RemoteAppleDisplayUIView(display: display)
    }

    func updateUIView(_ view: RemoteAppleDisplayUIView, context: Context) {
        view.videoSize = display.size
        view.isKeyboardRequested = isKeyboardShown
    }
}

private final class RemoteAppleDisplayUIView: UIView, UIKeyInput {
    private let display: UTMRemoteAppleDisplay
    private var dragButtons = 0
    var videoSize = CGSize.zero
    var isKeyboardRequested = false {
        didSet {
            guard isKeyboardRequested != oldValue else {
                return
            }
            if isKeyboardRequested {
                becomeFirstResponder()
            } else {
                resignFirstResponder()
            }
        }
    }

    init(display: UTMRemoteAppleDisplay) {
        self.display = display
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(display.layer)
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
    }

    /// A point of the view as a point of the frame, from 0 to 1 from the top left.
    private func framePoint(_ point: CGPoint) -> CGPoint {
        let video = videoSize.width > 0 && videoSize.height > 0 ? AVMakeRect(aspectRatio: videoSize, insideRect: bounds) : bounds
        return CGPoint(x: min(max((point.x - video.minX) / max(video.width, 1), 0), 1),
                       y: min(max((point.y - video.minY) / max(video.height, 1), 0), 1))
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: framePoint(recognizer.location(in: self)), button: 1)
    }

    @objc private func rightTapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: framePoint(recognizer.location(in: self)), button: 2)
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        let point = framePoint(recognizer.location(in: self))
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
        display.movePointer(to: framePoint(recognizer.location(in: self)), buttons: 0)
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

    func insertText(_ text: String) {
        if text == "\n" {
            display.key(0x1C, isDown: true)
            display.key(0x1C, isDown: false)
        } else {
            display.type(text)
        }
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
    @State private var display: UTMRemoteAppleDisplay?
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
                            try await display.open()
                            self.display = display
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
        .fullScreenCover(item: $display) { display in
            UTMRemoteAppleDisplayView(display: display)
        }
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
