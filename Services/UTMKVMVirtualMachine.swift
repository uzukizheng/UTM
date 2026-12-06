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
import AppKit

/// A physical computer shown and controlled through a USB KVM, such as the NanoKVM-USB.
///
/// Starting connects to the KVM's video capture device and serial port, and stopping disconnects from them. Neither
/// does anything to the computer itself, which keeps running.
@available(iOS, unavailable, message: "USB KVM devices are not available on iOS")
final class UTMKVMVirtualMachine: UTMVirtualMachine {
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
            false
        }

        var supportsRemoteSession: Bool {
            false
        }
    }

    static let capabilities = Capabilities()

    /// Seconds to wait for the KVM to answer when it is connected.
    private static let deviceInfoTimeout: TimeInterval = 0.5

    private(set) var pathUrl: URL {
        didSet {
            if isScopedAccess {
                oldValue.stopAccessingSecurityScopedResource()
            }
            isScopedAccess = pathUrl.startAccessingSecurityScopedResource()
        }
    }

    private(set) var isShortcut: Bool = false

    let isRunningAsDisposible: Bool = false

    weak var delegate: (any UTMVirtualMachineDelegate)?

    var onConfigurationChange: (() -> Void)?

    var onStateChange: (() -> Void)?

    private(set) var config: UTMKVMConfiguration {
        willSet {
            onConfigurationChange?()
        }
    }

    private(set) var registryEntry: UTMRegistryEntry {
        willSet {
            onConfigurationChange?()
        }
    }

    private(set) var state: UTMVirtualMachineState = .stopped {
        willSet {
            onStateChange?()
        }

        didSet {
            delegate?.virtualMachine(self, didTransitionToState: state)
        }
    }

    private(set) var screenshot: UTMVirtualMachineScreenshot? {
        willSet {
            onStateChange?()
        }
    }

    /// There is no state to save: disconnecting leaves the computer running.
    var snapshotUnsupportedError: Error? {
        UTMKVMVirtualMachineError.stateNotSaved
    }

    let isHeadless: Bool = false

    private var isScopedAccess: Bool = false

    private weak var screenshotTimer: Timer?

    /// Picture and sound of the computer while connected.
    @MainActor private(set) var capture: UTMKVMCapture?

    /// Keyboard and pointer of the computer while connected.
    @MainActor private(set) var device: UTMKVMDevice?

    /// What the KVM answered when it was connected, if it did.
    @MainActor private(set) var deviceInfo: UTMKVMDeviceInfo?

    /// Set when a stop is asked for while connecting, such as when the window is closed then.
    @MainActor private var isStopRequested: Bool = false

    /// The picture and input of the computer for UTM Remote, kept for as long as the machine is, as it holds
    /// what a client scrolled less than a step.
    @MainActor private(set) lazy var remoteDisplay = UTMKVMRemoteDisplay(capture: { [weak self] in
        self?.capture
    }, device: { [weak self] in
        self?.device
    })

    @MainActor required init(packageUrl: URL, configuration: UTMKVMConfiguration, isShortcut: Bool = false) throws {
        self.isScopedAccess = packageUrl.startAccessingSecurityScopedResource()
        self.config = configuration
        self.pathUrl = packageUrl
        self.isShortcut = isShortcut
        self.registryEntry = UTMRegistryEntry.empty
        self.registryEntry = loadRegistry()
        self.screenshot = loadScreenshot()
    }

    deinit {
        if isScopedAccess {
            pathUrl.stopAccessingSecurityScopedResource()
        }
    }

    @MainActor func reload(from packageUrl: URL?) throws {
        let packageUrl = packageUrl ?? pathUrl
        guard let newConfig = try UTMKVMConfiguration.load(from: packageUrl) as? UTMKVMConfiguration else {
            throw UTMConfigurationError.invalidBackend
        }
        config = newConfig
        pathUrl = packageUrl
        updateConfigFromRegistry()
    }

    // MARK: - Connecting

    @MainActor func start(options: UTMVirtualMachineStartOptions = []) async throws {
        guard state == .stopped else {
            return
        }
        state = .starting
        isStopRequested = false
        do {
            try await connect()
            if isStopRequested {
                await disconnect()
                state = .stopped
                return
            }
            state = .started
            if screenshotTimer == nil {
                screenshotTimer = startScreenshotTimer()
            }
            try? updateLastModified()
        } catch {
            await disconnect()
            state = .stopped
            throw error
        }
    }

    @MainActor private func connect() async throws {
        let settings = config.device
        guard let videoDeviceID = settings.videoDeviceID else {
            throw UTMKVMVirtualMachineError.videoDeviceNotSelected
        }
        guard let serialPortPath = settings.serialPortPath else {
            throw UTMKVMVirtualMachineError.serialPortNotSelected
        }
        guard let videoDevice = UTMKVMCapture.videoDevice(withID: videoDeviceID) else {
            throw UTMKVMVirtualMachineError.videoDeviceNotFound(settings.videoDeviceName ?? videoDeviceID)
        }
        guard FileManager.default.fileExists(atPath: serialPortPath) else {
            throw UTMKVMVirtualMachineError.serialPortNotFound(serialPortPath)
        }
        // asked only once the KVM is plugged in
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw UTMKVMVirtualMachineError.cameraAccessDenied
        }
        var audioDevice: AVCaptureDevice?
        if settings.isSoundEnabled, let audioInput = UTMKVMCapture.audioDevice(of: videoDevice) {
            // without access, the picture is shown without sound
            if await AVCaptureDevice.requestAccess(for: .audio) {
                audioDevice = audioInput
            }
        }
        let capture = try UTMKVMCapture(videoDevice: videoDevice, resolution: settings.videoResolution, audioDevice: audioDevice)
        capture.onDisconnect = { [weak self] error in
            self?.didDisconnect(with: error)
        }
        self.capture = capture
        let device = try UTMKVMDevice(path: serialPortPath, baudRate: settings.serialBaudRate) { [weak self] error in
            Task { @MainActor in
                self?.didDisconnect(with: error)
            }
        }
        self.device = device
        try await capture.start()
        deviceInfo = await device.info(timeout: Self.deviceInfoTimeout)
        if let deviceInfo = deviceInfo {
            logger.debug("KVM \(serialPortPath) version \(deviceInfo.version), target connected: \(deviceInfo.isTargetConnected)")
        } else {
            logger.debug("KVM \(serialPortPath) did not answer")
        }
    }

    @MainActor private func disconnect() async {
        if let capture = capture {
            if isScreenshotEnabled {
                await takeScreenshot()
                try? saveScreenshot()
            }
            capture.stop()
        }
        capture = nil
        if let device = device {
            // releases anything held on the computer, which takes a few milliseconds
            await Task.detached(priority: .userInitiated) {
                device.close()
            }.value
        }
        device = nil
        deviceInfo = nil
    }

    /// The KVM went away while connected, such as when it was unplugged, which both of its devices may report.
    @MainActor private func didDisconnect(with error: Error) {
        guard state == .started else {
            return
        }
        state = .stopping
        Task { @MainActor in
            await disconnect()
            state = .stopped
            delegate?.virtualMachine(self, didErrorWithMessage: error.localizedDescription)
        }
    }

    /// Releases every key and button held on the computer, such as before UTM quits.
    @MainActor func releaseInput() {
        device?.releaseAllAndWait()
    }

    /// Disconnects from the KVM by any method. A request does not press the computer's power button.
    @MainActor func stop(usingMethod method: UTMVirtualMachineStopMethod = .request) async throws {
        if state == .starting {
            isStopRequested = true
            return
        }
        guard state == .started else {
            return
        }
        state = .stopping
        await disconnect()
        state = .stopped
    }

    /// Connects to the KVM again.
    @MainActor func restart() async throws {
        guard state == .started else {
            return
        }
        try await stop(usingMethod: .force)
        try await start()
    }

    func pause() async throws {
        throw UTMKVMVirtualMachineError.stateNotSaved
    }

    func resume() async throws {
        throw UTMKVMVirtualMachineError.stateNotSaved
    }

    // MARK: - Screenshot

    @discardableResult @MainActor
    func takeScreenshot() async -> Bool {
        guard let capture = capture else {
            return false
        }
        guard let image = await Task.detached(priority: .utility, operation: {
            capture.lastPicture()
        }).value else {
            return false
        }
        screenshot = UTMVirtualMachineScreenshot(wrapping: NSImage(cgImage: image, size: .zero))
        return true
    }

    func reloadScreenshotFromFile() {
        screenshot = loadScreenshot()
    }
}

// MARK: - Registry access

extension UTMKVMVirtualMachine {
    @MainActor func updateRegistryFromConfig() async throws {
        try await updateRegistryBasics()
    }

    @MainActor func updateConfigFromRegistry() {
        // a KVM keeps nothing in the registry besides the basics
    }

    @MainActor func changeUuid(to uuid: UUID, name: String? = nil, copyingEntry entry: UTMRegistryEntry? = nil) {
        config.information.uuid = uuid
        if let name = name {
            config.information.name = name
        }
        registryEntry = UTMRegistry.shared.entry(for: self)
        if let entry = entry {
            registryEntry.update(copying: entry)
        }
    }
}

// MARK: - Errors

enum UTMKVMVirtualMachineError: Error {
    case stateNotSaved
    case videoDeviceNotSelected
    case serialPortNotSelected
    case cameraAccessDenied
    case videoDeviceNotFound(String)
    case serialPortNotFound(String)
    case soundUnavailable
}

extension UTMKVMVirtualMachineError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .stateNotSaved:
            return NSLocalizedString("A computer connected through a USB KVM cannot be paused or have its state saved.", comment: "UTMKVMVirtualMachine")
        case .videoDeviceNotSelected:
            return NSLocalizedString("Choose the video capture device of the KVM in the settings.", comment: "UTMKVMVirtualMachine")
        case .serialPortNotSelected:
            return NSLocalizedString("Choose the serial port of the KVM in the settings.", comment: "UTMKVMVirtualMachine")
        case .cameraAccessDenied:
            return NSLocalizedString("UTM needs access to the camera to show the picture from the KVM. Allow UTM in System Settings > Privacy & Security > Camera.", comment: "UTMKVMVirtualMachine")
        case .videoDeviceNotFound(let name):
            return String.localizedStringWithFormat(NSLocalizedString("The video capture device %@ is not connected. Plug in the KVM, or choose its video capture device in the settings.", comment: "UTMKVMVirtualMachine"), name)
        case .serialPortNotFound(let path):
            return String.localizedStringWithFormat(NSLocalizedString("The serial port %@ is not connected. Plug in the KVM, or choose its serial port in the settings.", comment: "UTMKVMVirtualMachine"), path)
        case .soundUnavailable:
            return NSLocalizedString("The KVM has no sound: its video capture device has no audio input of the same name, or Play sound is off in its settings.", comment: "UTMKVMVirtualMachine")
        }
    }
}
