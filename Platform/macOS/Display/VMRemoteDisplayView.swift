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

/// Shows the display of a virtual machine that another Mac streams, and sends that Mac the keyboard and
/// the pointer.
///
/// The stream has no pointer of its own: the pointer of this Mac stands in for it.
final class VMRemoteDisplayView: NSView {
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
        kVK_Function: NSEvent.ModifierFlags.function.rawValue,
    ]

    /// The stream shown, or nil while there is none.
    var display: UTMRemoteAppleDisplay? {
        willSet {
            if newValue !== display {
                releaseAll()
            }
        }

        didSet {
            if let display = display {
                display.layer.videoGravity = .resizeAspect
                layer = display.layer
            } else {
                layer = CALayer()
                layer?.backgroundColor = NSColor.black.cgColor
            }
            wantsLayer = true
        }
    }

    /// Size of the picture in pixels, which sets where the pointer is on it.
    var pictureSize: CGSize = .zero

    /// While the window is key, keyboard shortcuts of this Mac such as Command-Tab go to the virtual machine.
    var capturesSystemKeys: Bool = false {
        didSet {
            updateSystemKeysCapture()
        }
    }

    @Setting("HandleInitialClick") private var isHandleInitialClick: Bool = false

    private var trackingArea: NSTrackingArea?
    private var keyUpMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private var isSystemKeysCaptured: Bool = false
    private var isCapsLockOn: Bool = false
    /// Scan codes of the keys held on the virtual machine.
    private var heldKeys: Set<Int> = []
    /// Buttons held on the virtual machine: 1 is the left, 2 the right and 4 the middle one.
    private var heldButtons: Int = 0
    /// The pointer on the picture, from 0 to 1 from the top left, where it was last sent.
    private var pointer: CGPoint = CGPoint(x: 0.5, y: 0.5)
    /// Parts of a scroll too small to send yet, as the Mac scrolls by whole pixels or lines.
    private var scrollRemainder: CGVector = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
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

    /// Where the picture is drawn in the view.
    private var pictureRect: CGRect {
        guard pictureSize.width > 0 && pictureSize.height > 0 else {
            return bounds
        }
        return AVMakeRect(aspectRatio: pictureSize, insideRect: bounds)
    }

    /// Lets go of every key and button held on the virtual machine, which would stay held there.
    func releaseAll() {
        guard let display = display else {
            heldKeys.removeAll()
            heldButtons = 0
            return
        }
        for scanCode in heldKeys {
            display.key(scanCode, isDown: false)
        }
        heldKeys.removeAll()
        if heldButtons != 0 {
            heldButtons = 0
            display.movePointer(to: pointer, buttons: 0)
        }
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
        releaseAll()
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
                MainActor.assumeIsolated {
                    if notification.name == NSWindow.didResignKeyNotification {
                        // keys released while another window is key would stay held on the virtual machine
                        self?.releaseAll()
                    }
                    self?.updateSystemKeysCapture()
                }
            })
        }
        updateSystemKeysCapture()
    }

    /// Takes Command-Tab and other system shortcuts from this Mac only while the view has the keyboard.
    private func updateSystemKeysCapture() {
        let shouldCapture = capturesSystemKeys && window?.isKeyWindow == true && window?.firstResponder === self
        guard shouldCapture != isSystemKeysCaptured else {
            return
        }
        isSystemKeysCaptured = shouldCapture
        CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), shouldCapture ? .disable : .enable)
    }

    // MARK: - Keyboard

    private func setKey(_ keyCode: Int, isDown: Bool) {
        guard let display = display, let scanCodes = KeyCodeMap.keyCodeToScanCodes[keyCode] else {
            return
        }
        let scanCode = Int(scanCodes.down)
        if isDown {
            heldKeys.insert(scanCode)
        } else {
            heldKeys.remove(scanCode)
        }
        display.key(scanCode, isDown: isDown)
    }

    override func keyDown(with event: NSEvent) {
        // a held key is repeated by UTMRemoteAppleDisplay, which sends it as taps
        guard !event.isARepeat else {
            return
        }
        setKey(Int(event.keyCode), isDown: true)
    }

    override func keyUp(with event: NSEvent) {
        setKey(Int(event.keyCode), isDown: false)
    }

    override func flagsChanged(with event: NSEvent) {
        let keyCode = Int(event.keyCode)
        if keyCode == kVK_CapsLock {
            // this Mac reports the lock and not the key, so the key is tapped whenever the lock changes
            let isCapsLockOn = event.modifierFlags.contains(.capsLock)
            if isCapsLockOn != self.isCapsLockOn {
                self.isCapsLockOn = isCapsLockOn
                setKey(kVK_CapsLock, isDown: true)
                setKey(kVK_CapsLock, isDown: false)
            }
            return
        }
        guard let mask = Self.modifierKeyMasks[keyCode] else {
            return
        }
        let isDown = event.modifierFlags.rawValue & mask != 0
        setKey(keyCode, isDown: isDown)
        if !isDown && !event.modifierFlags.contains(.command) && (keyCode == kVK_Command || keyCode == kVK_RightCommand) {
            // any key up that AppKit kept while Command was held
            for scanCode in heldKeys where !isModifier(scanCode) {
                display?.key(scanCode, isDown: false)
                heldKeys.remove(scanCode)
            }
        }
    }

    private func isModifier(_ scanCode: Int) -> Bool {
        Self.modifierKeyMasks.keys.contains { KeyCodeMap.keyCodeToScanCodes[$0].map { Int($0.down) } == scanCode }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isSystemKeysCaptured, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        // the menu shortcuts of UTM go to the virtual machine
        keyDown(with: event)
        return true
    }

    // MARK: - Clipboard

    /// Edit > Copy, and Command-C: copies the selection in the virtual machine to this Mac's clipboard.
    @objc func copy(_ sender: Any?) {
        display?.copyToDevice()
    }

    /// Edit > Paste, and Command-V: pastes this Mac's clipboard in the virtual machine.
    @objc func paste(_ sender: Any?) {
        display?.pasteFromDevice()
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
        guard let display = display else {
            return
        }
        if event.phase == .began {
            scrollRemainder = .zero
        }
        // the Mac takes the deltas of a wheel, which the virtual machine turns as its own settings say: undo
        // this Mac's natural scrolling
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        scrollRemainder.dx += sign * event.scrollingDeltaX
        scrollRemainder.dy += sign * event.scrollingDeltaY
        let deltaX = scrollRemainder.dx.rounded(.towardZero)
        let deltaY = scrollRemainder.dy.rounded(.towardZero)
        scrollRemainder.dx -= deltaX
        scrollRemainder.dy -= deltaY
        guard deltaX != 0 || deltaY != 0 else {
            return
        }
        // a trackpad scrolls by pixels and a wheel by lines
        display.scroll(deltaX: Double(deltaX), deltaY: Double(deltaY), isLines: !event.hasPreciseScrollingDeltas)
    }

    /// Where the event happened on the picture, from 0 to 1 from the top left.
    private func picturePoint(of event: NSEvent) -> CGPoint? {
        let point = convert(event.locationInWindow, from: nil)
        let rect = pictureRect
        guard rect.width > 0 && rect.height > 0 else {
            return nil
        }
        let x = (point.x - rect.minX) / rect.width
        let y = isFlipped ? (point.y - rect.minY) / rect.height : (rect.maxY - point.y) / rect.height
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    /// Moves the pointer of the virtual machine to where the event happened on its picture.
    private func movePointer(to event: NSEvent) {
        guard let display = display, let point = picturePoint(of: event) else {
            return
        }
        pointer = point
        display.movePointer(to: point, buttons: heldButtons)
    }

    /// Presses or releases a button where the event happened, which may not have been moved to before, such as for a
    /// click on a touch display.
    private func pressButton(of event: NSEvent, isPressed: Bool) {
        guard let display = display else {
            return
        }
        let bit: Int
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            bit = 1
        case .rightMouseDown, .rightMouseUp:
            bit = 2
        default:
            bit = 4
        }
        if let point = picturePoint(of: event) {
            pointer = point
        }
        // move there first with the buttons held so far, so that the press does not drag
        display.movePointer(to: pointer, buttons: heldButtons)
        if isPressed {
            heldButtons |= bit
        } else {
            heldButtons &= ~bit
        }
        display.movePointer(to: pointer, buttons: heldButtons)
    }
}

extension VMRemoteDisplayView: NSMenuItemValidation {
    /// Copy and Paste work while the clipboard is shared; otherwise their keys go to the virtual machine.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) || menuItem.action == #selector(paste(_:)) {
            return display?.canShareClipboard == true
        }
        return true
    }
}

// MARK: - Accessibility

extension VMRemoteDisplayView {
    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override func accessibilityLabel() -> String? {
        NSLocalizedString("Virtual Machine Screen", comment: "VMRemoteDisplayView")
    }
}
