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
import Carbon.HIToolbox

/// Shows the picture of a computer behind a USB KVM and sends it the keyboard and mouse.
final class VMKVMDisplayView: NSView {
    /// Points of a trackpad scroll that make one step of the wheel.
    private static let pointsPerScrollStep: CGFloat = 12

    /// Device dependent bits of `NSEvent.ModifierFlags` that tell the left and right modifier keys apart.
    private static let modifierKeyMasks: [Int: UInt] = [
        kVK_Control: 0x1,
        kVK_Shift: 0x2,
        kVK_RightShift: 0x4,
        kVK_Command: 0x8,
        kVK_RightCommand: 0x10,
        kVK_Option: 0x20,
        kVK_RightOption: 0x40,
        kVK_RightControl: 0x2000,
    ]

    /// Keyboard and pointer of the computer, or nil while it is not connected.
    weak var device: UTMKVMDevice? {
        willSet {
            if newValue !== device {
                device?.releaseAll()
            }
        }
    }

    /// Size of the computer's picture in pixels, which sets where the pointer is on it.
    var pictureSize: CGSize = .zero

    /// While the window is key, keyboard shortcuts of the host such as Command-Tab go to the computer.
    var capturesSystemKeys: Bool = false {
        didSet {
            updateSystemKeysCapture()
        }
    }

    @Setting("HandleInitialClick") private var isHandleInitialClick: Bool = false

    /// Only its renderer is used off the main thread.
    private nonisolated(unsafe) let displayLayer = AVSampleBufferDisplayLayer()
    private var trackingArea: NSTrackingArea?
    private var keyUpMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private var isSystemKeysCaptured: Bool = false
    private var isCapsLockOn: Bool = false
    private var scrollRemainder: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        if #available(macOS 10.15, *) {
            displayLayer.preventsDisplaySleepDuringVideoPlayback = false
        }
        layer = displayLayer
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let keyUpMonitor = keyUpMonitor {
            NSEvent.removeMonitor(keyUpMonitor)
        }
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if isSystemKeysCaptured {
            CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), .enable)
        }
    }

    // MARK: - Picture

    /// Shows a picture of the computer. May be called on any thread.
    nonisolated func display(_ sampleBuffer: CMSampleBuffer) {
        // shown as soon as it arrives rather than at its time stamp, which is in the capture's clock
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let attachment = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(attachment,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if #available(macOS 14, *) {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.status == .failed {
                renderer.flush()
            }
            renderer.enqueue(sampleBuffer)
        } else {
            DispatchQueue.main.async { [displayLayer] in
                if displayLayer.status == .failed {
                    displayLayer.flush()
                }
                displayLayer.enqueue(sampleBuffer)
            }
        }
    }

    /// Removes the picture.
    func clearPicture() {
        if #available(macOS 14, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            displayLayer.flushAndRemoveImage()
        }
    }

    /// Where the picture is drawn in the view.
    private var pictureRect: CGRect {
        guard pictureSize.width > 0 && pictureSize.height > 0 else {
            return bounds
        }
        return AVMakeRect(aspectRatio: pictureSize, insideRect: bounds)
    }

    // MARK: - Focus

    override var acceptsFirstResponder: Bool {
        true
    }

    override func becomeFirstResponder() -> Bool {
        if keyUpMonitor == nil {
            // AppKit does not send a key up to the view while Command is held
            keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                if let self = self, event.window === self.window, self.window?.firstResponder === self, event.modifierFlags.contains(.command) {
                    self.keyUp(with: event)
                }
                return event
            }
        }
        isCapsLockOn = NSEvent.modifierFlags.contains(.capsLock)
        updateSystemKeysCapture()
        return true
    }

    override func resignFirstResponder() -> Bool {
        if let keyUpMonitor = keyUpMonitor {
            NSEvent.removeMonitor(keyUpMonitor)
        }
        keyUpMonitor = nil
        device?.releaseAll()
        updateSystemKeysCapture()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        guard let window = window else {
            updateSystemKeysCapture()
            return
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] notification in
                if notification.name == NSWindow.didResignKeyNotification {
                    // keys released while another window is key would stay held on the computer
                    self?.device?.releaseAll()
                }
                self?.updateSystemKeysCapture()
            })
        }
        updateSystemKeysCapture()
    }

    /// Takes Command-Tab and other system shortcuts from the host only while the view has the keyboard.
    private func updateSystemKeysCapture() {
        let shouldCapture = capturesSystemKeys && window?.isKeyWindow == true && window?.firstResponder === self
        guard shouldCapture != isSystemKeysCaptured else {
            return
        }
        isSystemKeysCaptured = shouldCapture
        CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), shouldCapture ? .disable : .enable)
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        // the computer repeats a key that is held by itself
        guard !event.isARepeat, let usage = UTMKVMKeyMap.usage(forKeyCode: event.keyCode) else {
            return
        }
        device?.setKey(usage, isPressed: true)
    }

    override func keyUp(with event: NSEvent) {
        guard let usage = UTMKVMKeyMap.usage(forKeyCode: event.keyCode) else {
            return
        }
        device?.setKey(usage, isPressed: false)
    }

    override func flagsChanged(with event: NSEvent) {
        let keyCode = Int(event.keyCode)
        if keyCode == kVK_CapsLock {
            // the host reports the lock and not the key, so the key is tapped whenever the lock changes
            let isCapsLockOn = event.modifierFlags.contains(.capsLock)
            if isCapsLockOn != self.isCapsLockOn {
                self.isCapsLockOn = isCapsLockOn
                device?.pressAndRelease([UTMKVMKeyMap.capsLock])
            }
            return
        }
        guard let mask = Self.modifierKeyMasks[keyCode], let usage = UTMKVMKeyMap.usage(forKeyCode: event.keyCode) else {
            return
        }
        let isPressed = event.modifierFlags.rawValue & mask != 0
        device?.setKey(usage, isPressed: isPressed)
        if !isPressed && !event.modifierFlags.contains(.command) && (keyCode == kVK_Command || keyCode == kVK_RightCommand) {
            // any key up that AppKit kept while Command was held
            device?.releaseKeys()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isSystemKeysCaptured, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        // the menu shortcuts of UTM go to the computer
        keyDown(with: event)
        return true
    }

    // MARK: - Pointer

    override func updateTrackingAreas() {
        if let trackingArea = trackingArea {
            removeTrackingArea(trackingArea)
        }
        let trackingArea = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea
        super.updateTrackingAreas()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isHandleInitialClick
    }

    override func mouseMoved(with event: NSEvent) {
        movePointer(to: event)
    }

    override func mouseDragged(with event: NSEvent) {
        movePointer(to: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        movePointer(to: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        movePointer(to: event)
    }

    override func mouseDown(with event: NSEvent) {
        pressButton(of: event, isPressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        pressButton(of: event, isPressed: false)
    }

    override func rightMouseDown(with event: NSEvent) {
        pressButton(of: event, isPressed: true)
    }

    override func rightMouseUp(with event: NSEvent) {
        pressButton(of: event, isPressed: false)
    }

    override func otherMouseDown(with event: NSEvent) {
        pressButton(of: event, isPressed: true)
    }

    override func otherMouseUp(with event: NSEvent) {
        pressButton(of: event, isPressed: false)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began {
            scrollRemainder = 0
        }
        // a wheel scrolls in lines and a trackpad in points
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / Self.pointsPerScrollStep : event.scrollingDeltaY
        scrollRemainder += delta
        let steps = Int(scrollRemainder.rounded(.towardZero))
        scrollRemainder -= CGFloat(steps)
        device?.scroll(by: steps)
    }

    /// Moves the pointer of the computer to where the event happened on its picture.
    private func movePointer(to event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let rect = pictureRect
        guard rect.width > 0 && rect.height > 0 else {
            return
        }
        device?.movePointer(x: (point.x - rect.minX) / rect.width, y: (rect.maxY - point.y) / rect.height)
    }

    /// Presses or releases a button where the event happened, which may not have been moved to before, such as for a
    /// click on a touch display.
    private func pressButton(of event: NSEvent, isPressed: Bool) {
        movePointer(to: event)
        let buttonNumber: Int
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            buttonNumber = 0
        case .rightMouseDown, .rightMouseUp:
            buttonNumber = 1
        default:
            buttonNumber = event.buttonNumber
        }
        device?.setButton(buttonNumber, isPressed: isPressed)
    }
}

// MARK: - Accessibility

extension VMKVMDisplayView {
    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override func accessibilityLabel() -> String? {
        NSLocalizedString("Computer Screen", comment: "VMKVMDisplayView")
    }
}
