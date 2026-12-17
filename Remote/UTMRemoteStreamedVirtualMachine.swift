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

/// A virtual machine that runs on another Mac, which this one starts, stops and shows through its
/// connection to that Mac.
protocol UTMRemoteVirtualMachine: UTMVirtualMachine {
    /// The connection to the Mac the virtual machine runs on.
    var server: UTMRemoteClient.Remote { get }

    /// Whether this virtual machine is configured with FlClash networking.
    @MainActor var usesFlClash: Bool { get }

    /// Uses a new connection to the Mac, made after the last one failed.
    func replaceServer(_ server: UTMRemoteClient.Remote)

    /// Takes the state the Mac says the virtual machine is in.
    func updateRemoteState(_ state: UTMVirtualMachineState) async

    /// Takes the name the Mac gives the virtual machine now, which changes when it is renamed there.
    @MainActor func updateName(_ name: String)

    /// Fetches the last picture of the virtual machine that the Mac saved.
    func loadScreenshotFromServer() async
}

/// A virtual machine on another Mac whose display that Mac streams: an Apple virtual machine, or a
/// computer behind a USB KVM. Its configuration is read from the Mac to show what it is, and cannot be
/// changed from here.
final class UTMRemoteStreamedVirtualMachine<Configuration: UTMConfiguration>: UTMRemoteVirtualMachine {
    struct Capabilities: UTMVirtualMachineCapabilities {
        var supportsProcessKill: Bool {
            false
        }

        var supportsSnapshots: Bool {
            false
        }

        var supportsScreenshots: Bool {
            true
        }

        var supportsDisposibleMode: Bool {
            false
        }

        var supportsRecoveryMode: Bool {
            true
        }

        var supportsRemoteSession: Bool {
            false
        }
    }

    static var capabilities: Capabilities {
        Capabilities()
    }

    /// The ID the Mac knows the virtual machine by.
    let id: UUID

    private let serverLock = NSLock()
    private var _server: UTMRemoteClient.Remote

    var server: UTMRemoteClient.Remote {
        serverLock.lock()
        defer {
            serverLock.unlock()
        }
        return _server
    }

    @MainActor var usesFlClash: Bool {
        if let appleConfig = config as? UTMAppleConfiguration {
            return appleConfig.networks.contains(where: { $0.mode == .flClash })
        }
        if let qemuConfig = config as? UTMQemuConfiguration {
            return qemuConfig.networks.contains(where: { $0.mode == .flClash })
        }
        return false
    }

    /// Where the virtual machine is on the Mac.
    private(set) var pathUrl: URL

    private(set) var isShortcut: Bool

    let isRunningAsDisposible: Bool = false

    weak var delegate: (any UTMVirtualMachineDelegate)?

    var onConfigurationChange: (() -> Void)?

    var onStateChange: (() -> Void)?

    private(set) var config: Configuration {
        willSet {
            onConfigurationChange?()
        }
    }

    private(set) var registryEntry: UTMRegistryEntry {
        willSet {
            onConfigurationChange?()
        }
    }

    private var _state: RemoteOperationState!

    private(set) var state: UTMVirtualMachineState = .stopped {
        willSet {
            onStateChange?()
        }

        didSet {
            delegate?.virtualMachine(self, didTransitionToState: state)
        }
    }

    var screenshot: UTMVirtualMachineScreenshot? {
        willSet {
            onStateChange?()
        }
    }

    let snapshotUnsupportedError: Error? = nil

    var isHeadless: Bool {
        false
    }

    init(packageUrl: URL, configuration: Configuration, isShortcut: Bool) throws {
        throw UTMVirtualMachineError.notImplemented
    }

    init(forRemoteServer server: UTMRemoteClient.Remote, remotePath: String, isShortcut: Bool, entry: UTMRegistryEntry, config: Configuration) {
        self.id = entry.uuid
        self._server = server
        self.pathUrl = URL(fileURLWithPath: remotePath)
        self.isShortcut = isShortcut
        self.config = config
        self.registryEntry = entry
        _state = RemoteOperationState(owner: self)
    }

    func reload(from packageUrl: URL?) throws {
        throw UTMVirtualMachineError.notImplemented
    }

    func updateRegistryFromConfig() async throws {
        // the registry entry is only kept here, and the configuration is the Mac's
    }

    func updateConfigFromRegistry() {
        // not needed
    }

    func changeUuid(to uuid: UUID, name: String?, copyingEntry entry: UTMRegistryEntry?) {
        // not needed
    }

    func reloadScreenshotFromFile() throws {
        // the picture is on the Mac: see `loadScreenshotFromServer()`
    }

    func replaceServer(_ server: UTMRemoteClient.Remote) {
        serverLock.lock()
        _server = server
        serverLock.unlock()
    }

    @MainActor func updateName(_ name: String) {
        guard config.information.name != name else {
            return
        }
        // the configurations both kinds use can be renamed, but the protocol they share does not say so
        if let config = config as? UTMAppleConfiguration {
            config.information.name = name
        } else if let config = config as? UTMKVMConfiguration {
            config.information.name = name
        }
    }

    func loadScreenshotFromServer() async {
        if let url = try? await server.getPackageFile(for: id, relativePathComponents: [kUTMBundleScreenshotFilename]) {
            screenshot = UTMVirtualMachineScreenshot(contentsOfURL: url)
        }
    }
}

// MARK: - Operations

extension UTMRemoteStreamedVirtualMachine {
    func start(options: UTMVirtualMachineStartOptions) async throws {
        try await _state.operation(before: .stopped, during: .starting, after: .started) {
            // the Mac shows the virtual machine in its own window there, which it streams from
            _ = try await server.startVirtualMachine(id: id, options: options)
        }
    }

    func stop(usingMethod method: UTMVirtualMachineStopMethod) async throws {
        guard method != .request else {
            // the guest is only asked to shut down, and may not: the Mac says when it has
            try await server.stopVirtualMachine(id: id, method: method)
            return
        }
        try await _state.operation(before: [.started, .paused], during: .stopping, after: .stopped) {
            try await server.stopVirtualMachine(id: id, method: method)
        }
    }

    func restart() async throws {
        try await _state.operation(before: [.started, .paused], during: .stopping, after: .started) {
            try await server.restartVirtualMachine(id: id)
        }
    }

    func pause() async throws {
        try await _state.operation(before: .started, during: .pausing, after: .paused) {
            try await server.pauseVirtualMachine(id: id)
        }
    }

    func resume() async throws {
        try await _state.operation(before: .paused, during: .resuming, after: .started) {
            try await server.resumeVirtualMachine(id: id)
        }
    }

    func saveSnapshot(name: String?) async throws {
        try await _state.operation(before: [.started, .paused], during: .saving) {
            try await server.saveSnapshotVirtualMachine(id: id, name: name)
        }
    }

    func deleteSnapshot(name: String?) async throws {
        try await server.deleteSnapshotVirtualMachine(id: id, name: name)
    }

    func restoreSnapshot(name: String?) async throws {
        try await _state.operation(before: [.started, .paused], during: .restoring) {
            try await server.restoreSnapshotVirtualMachine(id: id, name: name)
        }
    }

    func updateRemoteState(_ state: UTMVirtualMachineState) async {
        await _state.updateRemoteState(state)
    }
}

// MARK: - State

/// Takes the state that operations and the Mac set.
private protocol RemoteStateOwner: AnyObject {
    func remoteStateDidChange(_ state: UTMVirtualMachineState)
}

extension UTMRemoteStreamedVirtualMachine: RemoteStateOwner {
    fileprivate func remoteStateDidChange(_ state: UTMVirtualMachineState) {
        self.state = state
    }
}

/// Runs one operation at a time on a virtual machine on another Mac. The state the Mac reports meanwhile is taken once
/// the operation is done, as the operation sets the state it expects first.
private actor RemoteOperationState {
    private weak var owner: (any RemoteStateOwner)?
    private var isInOperation: Bool = false
    private(set) var state: UTMVirtualMachineState = .stopped {
        didSet {
            owner?.remoteStateDidChange(state)
        }
    }
    private var remoteState: UTMVirtualMachineState?

    init(owner: any RemoteStateOwner) {
        self.owner = owner
    }

    func operation(before: UTMVirtualMachineState, during: UTMVirtualMachineState, after: UTMVirtualMachineState? = nil, body: () async throws -> Void) async throws {
        try await operation(before: [before], during: during, after: after, body: body)
    }

    func operation(before: Set<UTMVirtualMachineState>? = nil, during: UTMVirtualMachineState, after: UTMVirtualMachineState? = nil, body: () async throws -> Void) async throws {
        while isInOperation {
            await Task.yield()
        }
        if let before = before {
            guard before.contains(state) else {
                throw UTMRemoteStreamedVirtualMachineError.operationInProgress
            }
        }
        isInOperation = true
        remoteState = nil
        defer {
            isInOperation = false
            if let remoteState = remoteState {
                state = remoteState
            }
        }
        let previous = state
        state = during
        do {
            try await body()
        } catch {
            state = previous
            throw error
        }
        state = after ?? previous
    }

    func updateRemoteState(_ state: UTMVirtualMachineState) {
        self.remoteState = state
        if !isInOperation && self.state != state {
            self.state = state
        }
    }
}

enum UTMRemoteStreamedVirtualMachineError: LocalizedError {
    case operationInProgress

    var errorDescription: String? {
        switch self {
        case .operationInProgress:
            return NSLocalizedString("An operation is already in progress.", comment: "UTMRemoteStreamedVirtualMachine")
        }
    }
}
