//
// Copyright © 2020 osy. All rights reserved.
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
import Carbon.HIToolbox

extension UTMData {
    func run(vm: VMData, options: UTMVirtualMachineStartOptions = [], startImmediately: Bool = true) {
        var window: Any? = vmWindows[vm]
        if window == nil {
            let close = {
                self.vmWindows.removeValue(forKey: vm)
                window = nil
            }
            if let remoteVM = vm.wrapped as? any UTMRemoteVirtualMachine {
                // a virtual machine on another Mac, which streams its display
                let controller = VMDisplayRemoteWindowController(vm: remoteVM, onClose: close)
                controller.serverName = (self as? UTMRemoteData)?.serverName ?? ""
                window = controller
            }
            if let avm = vm.wrapped as? UTMAppleVirtualMachine {
                if avm.config.system.architecture == UTMAppleConfigurationSystem.currentArchitecture {
                    let primarySerialIndex = avm.config.serials.firstIndex { $0.mode == .builtin }
                    if let primarySerialIndex = primarySerialIndex {
                        window = VMDisplayAppleTerminalWindowController(primaryForIndex: primarySerialIndex, vm: avm, onClose: close)
                    }
                    if !avm.config.displays.isEmpty {
                        window = VMDisplayAppleDisplayWindowController(vm: avm, onClose: close)
                    } else if avm.config.displays.isEmpty && window == nil {
                        window = VMHeadlessSessionState(for: avm, onStop: close)
                    }
                }
            }
            if let kvm = vm.wrapped as? UTMKVMVirtualMachine {
                window = VMDisplayKVMWindowController(vm: kvm, onClose: close)
            }
            if let qvm = vm.wrapped as? UTMQemuVirtualMachine {
                if !qvm.config.displays.isEmpty {
                    window = VMDisplayQemuMetalWindowController(vm: qvm, onClose: close)
                } else if !qvm.config.serials.filter({ $0.mode == .builtin }).isEmpty {
                    window = VMDisplayQemuTerminalWindowController(vm: qvm, onClose: close)
                } else {
                    window = VMHeadlessSessionState(for: qvm, onStop: close)
                }
            }
            if window == nil {
                DispatchQueue.main.async {
                    self.alertItem = .message(NSLocalizedString("This virtual machine cannot be run on this machine.", comment: "UTMDataExtension"))
                }
            }
        }
        if let unwrappedWindow = window as? VMDisplayWindowController {
            vmWindows[vm] = unwrappedWindow
            vm.wrapped!.delegate = unwrappedWindow
            unwrappedWindow.showWindow(nil)
            // a hidden app's window is not visible and making it main throws
            if unwrappedWindow.window!.canBecomeMain {
                unwrappedWindow.window!.makeMain()
            }
            if startImmediately {
                unwrappedWindow.requestAutoStart(options: options)
            }
        } else if let unwrappedWindow = window as? VMHeadlessSessionState {
            vmWindows[vm] = unwrappedWindow
            if startImmediately {
                if vm.wrapped!.state == .paused {
                    vm.wrapped!.requestVmResume()
                } else if vm.wrapped!.state == .stopped {
                    vm.wrapped!.requestVmStart(options: options)
                }
            }
        } else {
            logger.critical("Failed to create window controller.")
        }
    }
    
    /// Start a remote session and return SPICE server port.
    /// - Parameters:
    ///   - vm: VM to start
    ///   - options: Start options
    ///   - server: Remote server
    /// - Returns: Port number to SPICE server
    func startRemote(vm: VMData, options: UTMVirtualMachineStartOptions, forClient client: UTMRemoteServer.Remote) async throws -> UTMRemoteMessageServer.StartVirtualMachine.ServerInformation {
        if vm.wrapped is UTMAppleVirtualMachine || vm.wrapped is UTMKVMVirtualMachine {
            // an Apple VM, or a computer behind a USB KVM, is shown in its own window, which clients stream with
            // OpenDisplay: there is no SPICE server
            try await startInWindow(vm: vm, options: options.subtracting(.remoteSession))
            return .init(spicePortInternal: 0, spicePortExternal: nil, spiceHostExternal: nil, spicePublicKey: Data(), spicePassword: "")
        }
        guard let wrapped = vm.wrapped as? UTMQemuVirtualMachine, type(of: wrapped).capabilities.supportsRemoteSession else {
            throw UTMDataError.unsupportedBackend
        }
        if let existingSession = vmWindows[vm] as? VMRemoteSessionState, let spiceServerInfo = wrapped.spiceServerInfo {
            if wrapped.state == .paused {
                try await wrapped.resume()
            }
            existingSession.client = client
            return spiceServerInfo
        }
        guard vmWindows[vm] == nil else {
            throw UTMDataError.virtualMachineUnavailable
        }
        let session = VMRemoteSessionState(for: wrapped, client: client) {
            self.vmWindows.removeValue(forKey: vm)
        }
        try await wrapped.start(options: options.union(.remoteSession))
        vmWindows[vm] = session
        guard let spiceServerInfo = wrapped.spiceServerInfo else {
            throw UTMDataError.unsupportedBackend
        }
        return spiceServerInfo
    }

    /// Opens the window of a virtual machine and starts it there, or resumes it, as the window does on its own. It returns
    /// once the virtual machine runs, so that the client that asked learns whether it did, and why not: otherwise only
    /// this Mac's window would say.
    private func startInWindow(vm: VMData, options: UTMVirtualMachineStartOptions) async throws {
        run(vm: vm, options: options, startImmediately: false)
        guard let wrapped = vm.wrapped, let window = vmWindows[vm] else {
            throw NSLocalizedString("This virtual machine cannot be run on this machine.", comment: "UTMDataExtension")
        }
        if let window = window as? VMDisplayWindowController, !window.shouldAutoStartVM {
            // macOS is still to be installed, which the window asks for here
            return
        }
        do {
            switch wrapped.state {
            case .stopped:
                try await wrapped.start(options: options)
            case .paused:
                try await wrapped.resume()
                try? await wrapped.deleteSnapshot(name: nil)
            default:
                // already running, or on its way there or back: the client is told as the state changes
                break
            }
        } catch {
            wrapped.delegate?.virtualMachine(wrapped, didErrorWithMessage: error.localizedDescription)
            throw error
        }
    }

    func stop(vm: VMData) {
        guard let wrapped = vm.wrapped else {
            return
        }
        Task {
            if wrapped.registryEntry.isSuspended && !wrapped.isRunningAsDisposible {
                try? await wrapped.deleteSnapshot(name: nil)
            }
            if vm.state == .started || vm.state == .paused {
                try? await wrapped.stop(usingMethod: .force)
            } else {
                try? await wrapped.stop(usingMethod: .kill)
            }
            await MainActor.run {
                self.close(vm: vm)
            }
        }
    }
    
    func close(vm: VMData) {
        if let window = vmWindows.removeValue(forKey: vm) as? VMDisplayWindowController {
            DispatchQueue.main.async {
                window.close()
            }
        }
    }
}
