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

import Combine
import SwiftConnect

/// Window of a virtual machine that runs on another Mac, which streams its display here.
///
/// It shows and controls the virtual machine as its own window there does, and says under its title how fast the
/// connection is. Closing it only stops showing the virtual machine, which keeps running on the other Mac, so closing is
/// neither confirmed nor saved.
class VMDisplayRemoteWindowController: VMDisplayWindowController {
    /// How long a virtual machine has to report that it stopped after its display closed, before the window says why
    /// the display closed.
    private static let closeGracePeriod: UInt64 = 2 * NSEC_PER_SEC
    /// How many times the other Mac may refuse the display, asked for a second apart: a virtual machine that just started
    /// has no picture yet.
    private static let openAttempts = 15

    private var remoteView: VMRemoteDisplayView!

    /// The stream of the virtual machine's display, while the window shows it.
    private(set) var remoteDisplay: UTMRemoteAppleDisplay?

    /// Name of the Mac the virtual machine runs on, shown under the title.
    var serverName: String = "" {
        didSet {
            updateSubtitle()
        }
    }

    private var displayObservers: Set<AnyCancellable> = []
    /// Why the latest copy or paste failed, shown under the title for a moment.
    private var clipboardFailure: UTMRemoteAppleDisplay.ClipboardNote?

    /// Picture size, in pixels, the window was last fitted to.
    private var fittedSize: CGSize?

    @Setting("FullScreenAutoCapture") private var isFullScreenAutoCapture: Bool = false
    /// Frames a second and bitrate asked of the other Mac, kept under the same names as in UTM Remote. A bitrate of 0
    /// lets the other Mac adapt it to the connection.
    @Setting(UTMRemoteAppleDisplay.frameRateKey) private var frameRate: Int = 60
    @Setting(UTMRemoteAppleDisplay.bitrateKey) private var bitrate: Int = 0

    private var remoteVM: (any UTMRemoteVirtualMachine)! {
        vm as? any UTMRemoteVirtualMachine
    }

    override var stopsVirtualMachineOnClose: Bool {
        false
    }

    override func windowDidLoad() {
        remoteView = VMRemoteDisplayView()
        remoteView.translatesAutoresizingMaskIntoConstraints = false
        displayView.addSubview(remoteView)
        NSLayoutConstraint.activate([
            remoteView.topAnchor.constraint(equalTo: displayView.topAnchor),
            remoteView.leadingAnchor.constraint(equalTo: displayView.leadingAnchor),
            displayView.bottomAnchor.constraint(equalTo: remoteView.bottomAnchor),
            displayView.trailingAnchor.constraint(equalTo: remoteView.trailingAnchor),
        ])
        captureMouseToolbarButton.image = captureMouseToolbarButton.alternateImage // show capture keyboard image
        window!.title = vm.name
        updateSubtitle()
        super.windowDidLoad()
    }

    override func windowWillClose(_ notification: Notification) {
        remoteView.capturesSystemKeys = false
        closeDisplay()
        super.windowWillClose(notification)
    }

    override func windowShouldClose(_ sender: NSWindow) -> Bool {
        // the virtual machine keeps running on the other Mac, so there is nothing to confirm or save
        true
    }

    override func enterLive() {
        window!.title = vm.name
        remoteView.isHidden = false
        screenshotView.isHidden = true
        openDisplay()
        super.enterLive()
        // the other Mac's USB devices, drives, shared folders and keyboard shortcuts are not changed from here
        setControl([.drives, .sharedFolder, .windows, .keyboardShortcut], isEnabled: false)
        setControl(.usb, isEnabled: remoteFlClashServer != nil)
    }

    override func enterSuspended(isBusy busy: Bool) {
        if !busy && vm.state == .stopped {
            closeDisplay()
            remoteView.isHidden = true
            screenshotView.image = vm.screenshot?.image
            screenshotView.isHidden = false
        }
        captureMouseToolbarButton.state = .off
        captureMouseButtonPressed(self)
        super.enterSuspended(isBusy: busy)
    }

    // MARK: - Toolbar

    override func captureMouseButtonPressed(_ sender: Any) {
        remoteView.capturesSystemKeys = captureMouseToolbarButton.state == .on
    }

    override func resizeConsoleButtonPressed(_ sender: Any) {
        if let size = remoteDisplay?.size {
            fittedSize = nil
            fitWindow(to: size)
        }
    }

    // MARK: - Menu

    /// Adds the stream's frame rate and bitrate to the Virtual Machine menu: few people change them, so they are not
    /// in the toolbar.
    override func setupMainMenu() -> NSMenu {
        let menu = super.setupMainMenu()
        menu.addItem(.separator())
        let frameRates = UTMRemoteAppleDisplay.frameRates.map { frameRate in
            (title: String.localizedStringWithFormat(NSLocalizedString("%lld fps", comment: "VMDisplayRemoteWindowController"), frameRate), value: frameRate)
        }
        menu.addItem(choiceMenuItem(NSLocalizedString("Frame Rate", comment: "VMDisplayRemoteWindowController"), choices: frameRates, action: #selector(chooseFrameRate)))
        let bitrates = UTMRemoteAppleDisplay.bitrates.map { bitrate in
            (title: bitrate > 0 ? String.localizedStringWithFormat(NSLocalizedString("%lld Mbit/s", comment: "VMDisplayRemoteWindowController"), bitrate / 1_000_000) : NSLocalizedString("Automatic", comment: "VMDisplayRemoteWindowController"), value: bitrate)
        }
        menu.addItem(choiceMenuItem(NSLocalizedString("Bitrate", comment: "VMDisplayRemoteWindowController"), choices: bitrates, action: #selector(chooseBitrate)))
        return menu
    }

    /// An item whose submenu offers one choice of a value, kept in each choice's tag.
    private func choiceMenuItem(_ title: String, choices: [(title: String, value: Int)], action: Selector) -> NSMenuItem {
        let submenu = NSMenu(title: title)
        for choice in choices {
            let item = NSMenuItem(title: choice.title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = choice.value
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func chooseFrameRate(_ sender: NSMenuItem) {
        let frameRate = sender.tag
        self.frameRate = frameRate
        if let display = remoteDisplay {
            Task {
                await display.setFrameRate(frameRate)
            }
        }
    }

    @objc private func chooseBitrate(_ sender: NSMenuItem) {
        bitrate = sender.tag
        remoteDisplay?.setBitrate(sender.tag)
    }

    // MARK: - Display

    /// Opens the stream of the virtual machine's display, unless it is open.
    private func openDisplay() {
        guard remoteDisplay == nil, let remoteVM = remoteVM else {
            return
        }
        let display = UTMRemoteAppleDisplay(id: remoteVM.id, name: remoteVM.name, server: remoteVM.server, usesFlClash: remoteVM.usesFlClash)
        remoteDisplay = display
        remoteView.display = display
        display.$size.sink { [weak self] size in
            self?.fitWindow(to: size)
        }.store(in: &displayObservers)
        display.$closedReason.compactMap({ $0 }).sink { [weak self, weak display] reason in
            if let display = display {
                self?.displayDidClose(display, reason: reason)
            }
        }.store(in: &displayObservers)
        display.$clipboardNote.compactMap({ $0 }).filter(\.isFailure).sink { [weak self] note in
            self?.showClipboardFailure(note)
        }.store(in: &displayObservers)
        // the meter samples once a second, and the rest changes far less often
        display.traffic.objectWillChange.merge(with: display.objectWillChange).sink { [weak self] in
            DispatchQueue.main.async {
                self?.updateSubtitle()
            }
        }.store(in: &displayObservers)
        Task { @MainActor [weak self] in
            var refusals = 0
            while true {
                // the window may have closed, or the virtual machine stopped, while the display was asked for
                guard let self = self, self.remoteDisplay === display else {
                    return
                }
                do {
                    // on the connection in use, which a connection made again replaces
                    try await display.open(on: self.remoteVM.server, frameRate: self.frameRate, bitrate: self.bitrate)
                } catch {
                    guard self.remoteDisplay === display else {
                        return
                    }
                    // only the Mac's answers count: a connection that failed is being made again meanwhile
                    if error is PeerError {
                        refusals += 1
                    }
                    guard refusals < Self.openAttempts, self.vm.state == .started else {
                        self.closeDisplay()
                        self.showErrorAlert(error.localizedDescription)
                        return
                    }
                    try? await Task.sleep(nanoseconds: NSEC_PER_SEC)
                    continue
                }
                guard self.remoteDisplay === display else {
                    // no window shows it any more
                    display.close()
                    return
                }
                // sound plays here as it would on the other Mac
                display.setAudioEnabled(true)
                self.updateSubtitle()
                return
            }
        }
    }

    /// Stops the stream, if there is one.
    private func closeDisplay() {
        guard let display = remoteDisplay else {
            return
        }
        displayObservers.removeAll()
        remoteDisplay = nil
        remoteView.display = nil
        display.close()
        updateSubtitle()
    }

    /// The other Mac closed the stream. A virtual machine that stops closes its display before it says that it
    /// stopped, so the window waits a moment before it says why the display closed.
    private func displayDidClose(_ display: UTMRemoteAppleDisplay, reason: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.closeGracePeriod)
            guard let self = self, self.remoteDisplay === display else {
                return
            }
            self.closeDisplay()
            if self.vm.state == .started {
                self.showErrorAlert(reason)
            }
        }
    }

    /// Beeps, and says why under the title for a few seconds.
    private func showClipboardFailure(_ note: UTMRemoteAppleDisplay.ClipboardNote) {
        NSSound.beep()
        clipboardFailure = note
        updateSubtitle()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6 * NSEC_PER_SEC)
            if let self = self, self.clipboardFailure == note {
                self.clipboardFailure = nil
                self.updateSubtitle()
            }
        }
    }

    /// Says under the title which Mac the virtual machine runs on, and how fast the connection to it is.
    private func updateSubtitle() {
        guard isWindowLoaded, let window = window else {
            return
        }
        var parts: [String] = []
        if let display = remoteDisplay, display.isRelayed {
            parts.append(String.localizedStringWithFormat(NSLocalizedString("%@ through the relay", comment: "VMDisplayRemoteWindowController"), serverName))
        } else {
            parts.append(serverName)
        }
        if let display = remoteDisplay, display.isOpen {
            if display.recovery == .stalled {
                // closing the window and opening it again asks for the picture anew
                parts.append(NSLocalizedString("No picture", comment: "VMDisplayRemoteWindowController"))
            } else if display.recovery != nil {
                parts.append(NSLocalizedString("Reconnecting…", comment: "VMDisplayRemoteWindowController"))
            } else {
                let traffic = display.traffic
                if let roundTrip = traffic.roundTrip {
                    parts.append(String.localizedStringWithFormat(NSLocalizedString("Latency %d ms", comment: "VMDisplayRemoteWindowController"), Int(roundTrip.rounded())))
                }
                parts.append("↓ \(UTMRemoteTrafficMeter.format(traffic.received))  ↑ \(UTMRemoteTrafficMeter.format(traffic.sent))")
            }
        }
        if let failure = clipboardFailure {
            parts.append(failure.text)
        }
        window.subtitle = parts.filter({ !$0.isEmpty }).joined(separator: " · ")
    }

    // MARK: - Window

    /// Fits the window to a picture size, the first time it is shown, at the size the virtual machine's own window
    /// shows it as far as the screen allows.
    private func fitWindow(to pixelSize: CGSize) {
        guard let window = window, pixelSize.width > 0 && pixelSize.height > 0 else {
            return
        }
        remoteView.pictureSize = pixelSize
        let pictureSize = pointSize(of: pixelSize, in: window)
        window.contentAspectRatio = pictureSize
        guard fittedSize != pixelSize, !window.styleMask.contains(.fullScreen) else {
            return
        }
        fittedSize = pixelSize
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

    /// The size a picture takes on screen: one made for a Retina display takes a point for every two pixels across, as
    /// in the virtual machine's own window.
    private func pointSize(of pixelSize: CGSize, in window: NSWindow) -> CGSize {
        if let appleConfig = vm.config as? UTMAppleConfiguration, let display = appleConfig.displays.first, display.pixelsPerInch >= 226 {
            let scale = window.backingScaleFactor
            return CGSize(width: pixelSize.width / scale, height: pixelSize.height / scale)
        }
        return pixelSize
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

extension VMDisplayRemoteWindowController: NSMenuItemValidation {
    /// Ticks the frame rate and bitrate in use.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(chooseFrameRate) {
            menuItem.state = menuItem.tag == frameRate ? .on : .off
        } else if menuItem.action == #selector(chooseBitrate) {
            menuItem.state = menuItem.tag == bitrate ? .on : .off
        }
        return true
    }
}
