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

/// Settings of a physical computer which is shown and controlled through a USB KVM, such as the NanoKVM-USB.
///
/// The KVM's video capture device shows the computer's screen and its serial port types and clicks on the computer.
@available(iOS, unavailable, message: "USB KVM devices are not available on iOS")
final class UTMKVMConfiguration: UTMConfiguration {
    /// A physical computer has no drives in the package.
    typealias Drive = UTMAppleConfigurationDrive

    /// Basic information and icon
    @Published var _information: UTMConfigurationInfo = .init()

    @Published private var _device: UTMKVMConfigurationDevice = .init()

    var backend: UTMBackend {
        .kvm
    }

    enum CodingKeys: String, CodingKey {
        case information = "Information"
        case device = "KVM"
        case backend = "Backend"
        case configurationVersion = "ConfigurationVersion"
    }

    init() {
    }

    required init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let backend = try values.decodeIfPresent(UTMBackend.self, forKey: .backend) ?? .unknown
        guard backend == .kvm else {
            throw UTMConfigurationError.invalidBackend
        }
        let version = try values.decodeIfPresent(Int.self, forKey: .configurationVersion) ?? 0
        guard version >= Self.oldestVersion else {
            throw UTMConfigurationError.versionTooLow
        }
        guard version <= Self.currentVersion else {
            throw UTMConfigurationError.versionTooHigh
        }
        _information = try values.decode(UTMConfigurationInfo.self, forKey: .information)
        _device = try values.decode(UTMKVMConfigurationDevice.self, forKey: .device)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(_information, forKey: .information)
        try container.encode(_device, forKey: .device)
        try container.encode(UTMBackend.kvm, forKey: .backend)
        try container.encode(Self.currentVersion, forKey: .configurationVersion)
    }
}

/// The devices of a USB KVM on the host.
struct UTMKVMConfigurationDevice: Codable, Equatable {
    /// Speed of the serial port of the NanoKVM-USB.
    static let defaultBaudRate = 57600

    /// Identifier of the video capture device (`AVCaptureDevice.uniqueID`).
    var videoDeviceID: String?

    /// Name of the video capture device, shown when it is not plugged in.
    var videoDeviceName: String?

    /// Picture size to capture, or nil to choose one.
    var videoResolution: UTMKVMCapture.Resolution?

    /// Play the sound of the capture device's audio input, if it has one.
    var isSoundEnabled: Bool = true

    /// Path of the serial port, such as `/dev/cu.usbserial-1420`.
    var serialPortPath: String?

    /// Speed of the serial port.
    var serialBaudRate: Int = Self.defaultBaudRate

    enum CodingKeys: String, CodingKey {
        case videoDeviceID = "VideoDevice"
        case videoDeviceName = "VideoDeviceName"
        case videoResolution = "VideoResolution"
        case isSoundEnabled = "Sound"
        case serialPortPath = "SerialPort"
        case serialBaudRate = "BaudRate"
    }

    init() {
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        videoDeviceID = try values.decodeIfPresent(String.self, forKey: .videoDeviceID)
        videoDeviceName = try values.decodeIfPresent(String.self, forKey: .videoDeviceName)
        videoResolution = try values.decodeIfPresent(UTMKVMCapture.Resolution.self, forKey: .videoResolution)
        isSoundEnabled = try values.decodeIfPresent(Bool.self, forKey: .isSoundEnabled) ?? true
        serialPortPath = try values.decodeIfPresent(String.self, forKey: .serialPortPath)
        serialBaudRate = try values.decodeIfPresent(Int.self, forKey: .serialBaudRate) ?? Self.defaultBaudRate
    }
}

// MARK: - Public accessors

@MainActor extension UTMKVMConfiguration {
    var information: UTMConfigurationInfo {
        get {
            _information
        }

        set {
            _information = newValue
        }
    }

    var device: UTMKVMConfigurationDevice {
        get {
            _device
        }

        set {
            _device = newValue
        }
    }

    var drives: [UTMAppleConfigurationDrive] {
        get {
            []
        }

        set {
        }
    }
}

// MARK: - Saving data

@MainActor extension UTMKVMConfiguration {
    func prepareSave(for packageURL: URL) async throws {
    }

    func saveData(to dataURL: URL) async throws -> [URL] {
        try await _information.saveData(to: dataURL)
    }
}
