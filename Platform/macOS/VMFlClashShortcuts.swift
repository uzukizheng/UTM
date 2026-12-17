// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Carbon.HIToolbox

/// A global shortcut presents a chooser so it never switches a different VM.
@MainActor
final class VMFlClashShortcuts: NSObject {
    static let shared = VMFlClashShortcuts()
    static let preference = "FlClashGlobalShortcut"
    private weak var data: UTMData?
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func attach(to data: UTMData) {
        self.data = data
        if UserDefaults.standard.bool(forKey: Self.preference) {
            UserDefaults.standard.set(enable(true), forKey: Self.preference)
        }
    }

    func enable(_ enabled: Bool) -> Bool {
        if !enabled {
            if let key = key { UnregisterEventHotKey(key) }
            if let handler = handler { RemoveEventHandler(handler) }
            key = nil
            handler = nil
            return true
        }
        if key != nil { return true }
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            guard let event = event,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x5546434C, id.id == 1 else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in VMFlClashShortcuts.shared.choose() }
            return noErr
        }, 1, &kind, nil, &handler)
        guard result == noErr else { return false }
        let identifier = EventHotKeyID(signature: 0x5546434C, id: 1)
        guard RegisterEventHotKey(UInt32(kVK_ANSI_F), UInt32(controlKey | optionKey | cmdKey), identifier,
                                   GetApplicationEventTarget(), 0, &key) == noErr else {
            _ = enable(false)
            return false
        }
        return true
    }

    private func choose() {
        guard let data = data else { return }
        let choices = data.virtualMachines.filter { item in
            item.state == .started && (item.wrapped as? any UTMFlClashMachine)?.flClashSettings != nil
        }
        NSApp.activate(ignoringOtherApps: true)
        if choices.count == 1, let only = choices.first {
            show(only)
            return
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("FlClash", comment: "Shortcut")
        if choices.isEmpty {
            alert.informativeText = NSLocalizedString("No virtual machines are running in FlClash mode.", comment: "Shortcut")
            alert.runModal()
            return
        }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 305, height: 26))
        for (index, item) in choices.enumerated() {
            picker.addItem(withTitle: "\(index + 1) · \(item.detailsTitleLabel)")
        }
        alert.accessoryView = picker
        alert.addButton(withTitle: NSLocalizedString("Open", comment: "Shortcut"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Shortcut"))
        if alert.runModal() == .alertFirstButtonReturn, choices.indices.contains(picker.indexOfSelectedItem) {
            show(choices[picker.indexOfSelectedItem])
        }
    }

    func show(_ item: VMData) {
        guard let machine = item.wrapped as? any UTMFlClashMachine, machine.flClashSettings != nil else { return }
        let display = data?.vmWindows[item] as? VMDisplayWindowController
        VMFlClashWindows.shared.show(for: machine, beside: display?.window)
    }
}

/// Multiple displays and the menu bar share one monitor per VM session.
@MainActor
final class VMFlClashWindows: NSObject, NSWindowDelegate {
    static let shared = VMFlClashWindows()
    private var windows: [ObjectIdentifier: NSWindow] = [:]

    func show(for vm: any UTMVirtualMachine, beside display: NSWindow?, server: (() -> UTMRemoteClient.Remote?)? = nil) {
        guard vm.state == .started else { return }
        NSApp.activate(ignoringOtherApps: true)
        let key = ObjectIdentifier(vm)
        if let window = windows[key] {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.title = vm.name + " · FlClash"
        let close: () -> Void = { [weak window] in window?.performClose(nil) }
        let minimum: NSSize
        let isRemote: Bool
        if let machine = vm as? any UTMFlClashMachine, machine.flClashSettings != nil {
            let view = VMFlClashNodesView(source: .running(machine), vmName: vm.name, close: close)
            window.contentViewController = NSHostingController(rootView: view)
            minimum = VMFlClashNodesView.minimumWindowContentSize
            window.setContentSize(NSSize(width: 738, height: 520))
            isRemote = false
        } else if let server, server() != nil {
            let view = UTMRemoteFlClash(server: server, id: vm.id, name: vm.name, close: close)
            window.contentViewController = NSHostingController(rootView: view)
            minimum = UTMRemoteFlClash.minimumWindowContentSize
            window.setContentSize(NSSize(width: 544, height: 468))
            isRemote = true
        } else {
            return
        }
        window.minSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimum)).size
        addPin(to: window)
        window.delegate = self
        windows[key] = window
        let name = "FlClash.\(isRemote ? "remote" : "local").\(vm.id)"
        if !window.setFrameUsingName(name) {
            if let display, display.isVisible, !display.isMiniaturized, let screen = display.screen {
                let frame = Self.initialFrame(size: window.frame.size, minimum: window.minSize,
                                              beside: display.frame, in: screen.visibleFrame)
                window.setFrame(frame, display: false)
            } else {
                window.center()
            }
        }
        window.setFrameAutosaveName(name)
        window.makeKeyAndOrderFront(nil)
    }

    func close(for vm: any UTMVirtualMachine) {
        guard let window = windows[ObjectIdentifier(vm)] else { return }
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== window }
        // Detach the hosting view now so SwiftUI cancels its polling tasks.
        window.contentViewController = nil
    }

    private func addPin(to window: NSWindow) {
        let label = NSLocalizedString("Keep FlClash on Top", comment: "FlClash window")
        guard let image = NSImage(systemSymbolName: "pin", accessibilityDescription: label) else { return }
        let button = NSButton(image: image, target: self, action: #selector(togglePin(_:)))
        button.setButtonType(.toggle)
        button.alternateImage = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: label)
        button.isBordered = false
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.frame.size = NSSize(width: 36, height: 24)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = button
        window.addTitlebarAccessoryViewController(accessory)
    }

    @objc private func togglePin(_ button: NSButton) {
        button.window?.level = button.state == .on ? .floating : .normal
    }

    /// Use free space alongside the display first. Never move or resize the guest.
    static func initialFrame(size: NSSize, minimum: NSSize, beside guest: NSRect, in screen: NSRect) -> NSRect {
        let gap: CGFloat = 12
        let right = screen.maxX - guest.maxX - gap
        let left = guest.minX - screen.minX - gap
        let above = screen.maxY - guest.maxY - gap
        let below = guest.minY - screen.minY - gap
        var frame = NSRect(origin: .zero, size: size)
        if max(left, right) >= minimum.width {
            frame.size.width = min(size.width, max(left, right))
            frame.origin.x = right >= left ? guest.maxX + gap : guest.minX - gap - frame.width
            frame.origin.y = guest.maxY - frame.height
        } else {
            if max(above, below) >= minimum.height {
                frame.size.height = min(size.height, max(above, below))
            }
            frame.origin.x = right >= left ? screen.maxX - frame.width : screen.minX
            frame.origin.y = above > below ? screen.maxY - frame.height : screen.minY
        }
        frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
        frame.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
        return frame
    }
}
