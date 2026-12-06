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

import SwiftUI

/// Window of a computer behind a USB KVM.
///
/// Stopping only disconnects from the KVM, so it is neither confirmed nor saved, and there is nothing to pause.
class VMDisplayKVMWindowController: VMDisplayWindowController {
    private var kvmView: VMKVMDisplayView!

    private var kvmVM: UTMKVMVirtualMachine! {
        vm as? UTMKVMVirtualMachine
    }

    /// Picture size the window was last fitted to.
    private var fittedResolution: UTMKVMCapture.Resolution?

    @Setting("FullScreenAutoCapture") private var isFullScreenAutoCapture: Bool = false

    override func windowDidLoad() {
        kvmView = VMKVMDisplayView()
        kvmView.translatesAutoresizingMaskIntoConstraints = false
        displayView.addSubview(kvmView)
        NSLayoutConstraint.activate([
            kvmView.topAnchor.constraint(equalTo: displayView.topAnchor),
            kvmView.leadingAnchor.constraint(equalTo: displayView.leadingAnchor),
            displayView.bottomAnchor.constraint(equalTo: kvmView.bottomAnchor),
            displayView.trailingAnchor.constraint(equalTo: kvmView.trailingAnchor),
        ])
        captureMouseToolbarButton.image = captureMouseToolbarButton.alternateImage // show capture keyboard image
        window!.title = kvmVM.config.information.name
        super.windowDidLoad()
    }

    override func windowWillClose(_ notification: Notification) {
        kvmView.capturesSystemKeys = false
        kvmView.device = nil
        super.windowWillClose(notification)
    }

    override func enterLive() {
        window!.title = kvmVM.config.information.name
        if let capture = kvmVM.capture {
            kvmView.pictureSize = CGSize(width: capture.resolution.width, height: capture.resolution.height)
            capture.frameHandler = { [weak kvmView] sampleBuffer in
                kvmView?.display(sampleBuffer)
            }
            fitWindow(to: capture.resolution)
        }
        kvmView.device = kvmVM.device
        kvmView.isHidden = false
        screenshotView.isHidden = true
        if let deviceInfo = kvmVM.deviceInfo, !deviceInfo.isTargetConnected {
            window!.subtitle = NSLocalizedString("Keyboard and mouse are not connected to the computer", comment: "VMDisplayKVMWindowController")
        } else {
            window!.subtitle = ""
        }
        super.enterLive()
        setControl([.startPause, .restart, .usb, .drives, .sharedFolder, .windows], isEnabled: false)
    }

    override func enterSuspended(isBusy busy: Bool) {
        kvmView.device = nil
        if !busy {
            kvmView.isHidden = true
            kvmView.clearPicture()
            screenshotView.image = vm.screenshot?.image
            screenshotView.isHidden = false
        }
        captureMouseToolbarButton.state = .off
        captureMouseButtonPressed(self)
        super.enterSuspended(isBusy: busy)
    }

    // MARK: - Toolbar

    /// Disconnects without asking, as the computer keeps running.
    override func stopButtonPressed(_ sender: Any) {
        disconnect()
    }

    override func captureMouseButtonPressed(_ sender: Any) {
        kvmView.capturesSystemKeys = captureMouseToolbarButton.state == .on
    }

    override func resizeConsoleButtonPressed(_ sender: Any) {
        if let resolution = kvmVM.capture?.resolution {
            fittedResolution = nil
            fitWindow(to: resolution)
        }
    }

    override func updateStopButtonMenu(_ menu: NSMenu) {
        menu.autoenablesItems = false
        let item = NSMenuItem()
        item.title = NSLocalizedString("Disconnect", comment: "VMDisplayKVMWindowController")
        item.toolTip = NSLocalizedString("Stops showing and controlling the computer, which keeps running.", comment: "VMDisplayKVMWindowController")
        item.target = self
        item.action = #selector(disconnectMenuItemSelected)
        menu.addItem(item)
    }

    @objc private func disconnectMenuItemSelected(_ sender: Any) {
        disconnect()
    }

    private func disconnect() {
        guard vm.state == .started else {
            return
        }
        enterSuspended(isBusy: true) // early indicator
        vm.requestVmStop()
    }

    // MARK: - Window

    /// Fits the window to a picture size, the first time it is shown, with a pixel to a point as far as the screen
    /// allows.
    private func fitWindow(to resolution: UTMKVMCapture.Resolution) {
        guard let window = window, resolution.width > 0 && resolution.height > 0 else {
            return
        }
        let pictureSize = CGSize(width: resolution.width, height: resolution.height)
        window.contentAspectRatio = pictureSize
        guard fittedResolution != resolution, !window.styleMask.contains(.fullScreen) else {
            return
        }
        fittedResolution = resolution
        guard let screenFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame else {
            return
        }
        let maxContentSize = window.contentRect(forFrameRect: screenFrame).size
        let scale = min(1, maxContentSize.width / pictureSize.width, maxContentSize.height / pictureSize.height)
        let contentSize = CGSize(width: (pictureSize.width * scale).rounded(.down), height: (pictureSize.height * scale).rounded(.down))
        var frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: contentSize))
        // the top left corner stays where it is
        frame.origin = CGPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true, animate: true)
    }

    override func windowShouldClose(_ sender: NSWindow) -> Bool {
        // disconnecting leaves the computer running, so there is nothing to confirm or save
        true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if isFullScreenAutoCapture {
            captureMouseToolbarButton.state = .on
            captureMouseButtonPressed(self)
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if isFullScreenAutoCapture {
            captureMouseToolbarButton.state = .off
            captureMouseButtonPressed(self)
        }
    }
}

// MARK: - Keyboard shortcuts menu

extension VMDisplayKVMWindowController {
    override func updateKeyboardShortcutMenu(_ menu: NSMenu) {
        let keyboardShortcuts = UTMKeyboardShortcuts.shared.loadKeyboardShortcuts()
        for (index, keyboardShortcut) in keyboardShortcuts.enumerated() {
            let item = NSMenuItem()
            item.title = keyboardShortcut.title
            item.target = self
            item.action = #selector(keyboardShortcutHandler)
            item.tag = index
            // a key the KVM cannot press would make it a different shortcut
            item.isEnabled = keyboardShortcut.allSatisfy { $0.kvmUsage != nil }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let item = NSMenuItem()
        item.title = NSLocalizedString("Edit…", comment: "VMDisplayKVMWindowController")
        item.target = self
        item.action = #selector(keyboardShortcutEdit)
        menu.addItem(item)
    }

    @MainActor @objc private func keyboardShortcutHandler(sender: AnyObject) {
        let keyboardShortcuts = UTMKeyboardShortcuts.shared.loadKeyboardShortcuts()
        let item = sender as! NSMenuItem
        guard item.tag < keyboardShortcuts.count else {
            return
        }
        let usages = keyboardShortcuts[item.tag].compactMap { $0.kvmUsage }
        kvmVM.device?.pressAndRelease(usages)
    }

    @MainActor @objc private func keyboardShortcutEdit(sender: AnyObject) {
        guard let window = window else {
            return
        }
        let content = NSHostingController(rootView: VMKeyboardShortcutsView {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
        }.padding())
        var fittingSize = content.view.fittingSize
        fittingSize.width = 400
        let sheetWindow = NSWindow(contentViewController: content)
        sheetWindow.setContentSize(fittingSize)
        window.beginSheet(sheetWindow)
    }
}

private extension QEMUKeyCode {
    /// The USB usage (keyboard page) of the key, if it has one.
    var kvmUsage: UInt8? {
        switch self {
        case .keyA: return 0x04
        case .keyB: return 0x05
        case .keyC: return 0x06
        case .keyD: return 0x07
        case .keyE: return 0x08
        case .keyF: return 0x09
        case .keyG: return 0x0a
        case .keyH: return 0x0b
        case .keyI: return 0x0c
        case .keyJ: return 0x0d
        case .keyK: return 0x0e
        case .keyL: return 0x0f
        case .keyM: return 0x10
        case .keyN: return 0x11
        case .keyO: return 0x12
        case .keyP: return 0x13
        case .keyQ: return 0x14
        case .keyR: return 0x15
        case .keyS: return 0x16
        case .keyT: return 0x17
        case .keyU: return 0x18
        case .keyV: return 0x19
        case .keyW: return 0x1a
        case .keyX: return 0x1b
        case .keyY: return 0x1c
        case .keyZ: return 0x1d
        case .key1: return 0x1e
        case .key2: return 0x1f
        case .key3: return 0x20
        case .key4: return 0x21
        case .key5: return 0x22
        case .key6: return 0x23
        case .key7: return 0x24
        case .key8: return 0x25
        case .key9: return 0x26
        case .key0: return 0x27
        case .keyRet: return 0x28
        case .keyEsc: return 0x29
        case .keyBackspace: return 0x2a
        case .keyTab: return 0x2b
        case .keySpc: return 0x2c
        case .keyMinus: return 0x2d
        case .keyEqual: return 0x2e
        case .keyBracketLeft: return 0x2f
        case .keyBracketRight: return 0x30
        case .keyBackslash: return 0x31
        case .keySemicolon: return 0x33
        case .keyApostrophe: return 0x34
        case .keyGraveAccent: return 0x35
        case .keyComma: return 0x36
        case .keyDot: return 0x37
        case .keySlash: return 0x38
        case .keyCapsLock: return 0x39
        case .keyF1: return 0x3a
        case .keyF2: return 0x3b
        case .keyF3: return 0x3c
        case .keyF4: return 0x3d
        case .keyF5: return 0x3e
        case .keyF6: return 0x3f
        case .keyF7: return 0x40
        case .keyF8: return 0x41
        case .keyF9: return 0x42
        case .keyF10: return 0x43
        case .keyF11: return 0x44
        case .keyF12: return 0x45
        case .keyPrint, .keySysRq: return 0x46
        case .keyScrollLock: return 0x47
        case .keyPause: return 0x48
        case .keyInsert: return 0x49
        case .keyHome: return 0x4a
        case .keyPgUp: return 0x4b
        case .keyDelete: return 0x4c
        case .keyEnd: return 0x4d
        case .keyPgDn: return 0x4e
        case .keyRight: return 0x4f
        case .keyLeft: return 0x50
        case .keyDown: return 0x51
        case .keyUp: return 0x52
        case .keyNumLock: return 0x53
        case .keyKpDivide: return 0x54
        case .keyKpMultiply, .keyAsterisk: return 0x55
        case .keyKpSubtract: return 0x56
        case .keyKpAdd: return 0x57
        case .keyKpEnter: return 0x58
        case .keyKp1: return 0x59
        case .keyKp2: return 0x5a
        case .keyKp3: return 0x5b
        case .keyKp4: return 0x5c
        case .keyKp5: return 0x5d
        case .keyKp6: return 0x5e
        case .keyKp7: return 0x5f
        case .keyKp8: return 0x60
        case .keyKp9: return 0x61
        case .keyKp0: return 0x62
        case .keyKpDecimal: return 0x63
        case .keyLess: return 0x64
        case .keyMenu, .keyCompose: return 0x65
        case .keyPower: return 0x66
        case .keyKpEquals: return 0x67
        case .keyF13: return 0x68
        case .keyF14: return 0x69
        case .keyF15: return 0x6a
        case .keyF16: return 0x6b
        case .keyF17: return 0x6c
        case .keyF18: return 0x6d
        case .keyF19: return 0x6e
        case .keyF20: return 0x6f
        case .keyF21: return 0x70
        case .keyF22: return 0x71
        case .keyF23: return 0x72
        case .keyF24: return 0x73
        case .keyOpen: return 0x74
        case .keyHelp: return 0x75
        case .keyProps: return 0x76
        case .keyFront: return 0x77
        case .keyStop: return 0x78
        case .keyAgain: return 0x79
        case .keyUndo: return 0x7a
        case .keyCut: return 0x7b
        case .keyCopy: return 0x7c
        case .keyPaste: return 0x7d
        case .keyFind: return 0x7e
        case .keyAudioMute: return 0x7f
        case .keyVolumeUp: return 0x80
        case .keyVolumeDown: return 0x81
        case .keyKpComma: return 0x85
        case .keyRo: return 0x87
        case .keyHiragana, .keyKatakanaHiragana: return 0x88
        case .keyYen: return 0x89
        case .keyHenkan: return 0x8a
        case .keyMuhenkan: return 0x8b
        case .keyLang1: return 0x90
        case .keyLang2: return 0x91
        case .keyCtrl: return UTMKVMKeyMap.leftControl
        case .keyShift: return UTMKVMKeyMap.leftShift
        case .keyAlt: return UTMKVMKeyMap.leftAlt
        case .keyMetaL: return UTMKVMKeyMap.leftGUI
        case .keyCtrlR: return UTMKVMKeyMap.rightControl
        case .keyShiftR: return UTMKVMKeyMap.rightShift
        case .keyAltR: return UTMKVMKeyMap.rightAlt
        case .keyMetaR: return UTMKVMKeyMap.rightGUI
        default: return nil
        }
    }
}
