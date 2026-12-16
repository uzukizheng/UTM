// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Carbon.HIToolbox

/// Opens an existing VM's sheet, or a standalone panel for a headless guest.
/// A global shortcut presents a chooser so it never switches a different VM.
@MainActor
final class VMFlClashShortcuts: NSObject, NSWindowDelegate {
    static let shared = VMFlClashShortcuts()
    static let preference = "FlClashGlobalShortcut"
    private weak var data: UTMData?
    private var windows: [UUID: NSWindow] = [:]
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
        guard let machine = item.wrapped as? any UTMFlClashMachine, machine.state == .started,
              machine.flClashSettings != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let controller = data?.vmWindows[item] as? VMDisplayWindowController {
            controller.showWindow(nil)
            controller.showFlClashNodes()
        } else if let window = windows[item.id] {
            window.makeKeyAndOrderFront(nil)
        } else {
            let id = item.id
            let view = VMFlClashNodesView(source: .running(machine), vmName: machine.name) { [weak self] in
                self?.windows[id]?.close()
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = machine.name + " · FlClash"
            window.isReleasedWhenClosed = false
            window.delegate = self
            windows[id] = window
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== closing }
    }
}
