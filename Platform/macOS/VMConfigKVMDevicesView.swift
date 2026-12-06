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
import AVFoundation

/// Settings of a physical computer behind a USB KVM.
struct VMKVMSettingsView: View {
    @ObservedObject var config: UTMKVMConfiguration

    @State private var infoActive: Bool = true

    var body: some View {
        NavigationLink(destination: VMConfigInfoView(config: $config.information).scrollable().settingsToolbar(), isActive: $infoActive) {
            Label("Information", systemImage: "info.circle")
        }
        .accessibilityIdentifier(UTMAccessibilityID.Settings.information)
        NavigationLink {
            VMConfigKVMDevicesView(device: $config.device)
                .scrollable()
                .settingsToolbar()
        } label: {
            Label("USB KVM", systemImage: "cable.connector")
        }
    }
}

/// The devices of a USB KVM, in a form.
struct VMConfigKVMDevicesView: View {
    @Binding var device: UTMKVMConfigurationDevice

    var body: some View {
        VStack {
            Form {
                VMConfigKVMDevicesSections(device: $device)
            }
        }
    }
}

/// Pickers for the video capture device and the serial port of a USB KVM.
struct VMConfigKVMDevicesSections: View {
    @Binding var device: UTMKVMConfigurationDevice

    /// Picks the only video capture device and the only serial port when nothing is picked yet.
    var isPickingOnlyDevices: Bool = false

    @State private var videoDevices: [UTMKVMCapture.DeviceInfo] = []
    @State private var serialPorts: [UTMKVMSerialPort.Info] = []
    @State private var resolutions: [UTMKVMCapture.Resolution] = []

    private static let baudRates = [9600, 19200, 38400, 57600, 115200]

    var body: some View {
        Section {
            Picker("Video Capture", selection: videoDeviceID) {
                if device.videoDeviceID == nil {
                    Text("None").tag(String?.none)
                }
                ForEach(videoDevices) { videoDevice in
                    Text(videoDevice.name).tag(Optional(videoDevice.id))
                }
                if let id = device.videoDeviceID, !videoDevices.contains(where: { $0.id == id }) {
                    Text(notConnectedLabel(device.videoDeviceName ?? id)).tag(Optional(id))
                }
            }
            Picker("Resolution", selection: $device.videoResolution) {
                Text("Automatic").tag(UTMKVMCapture.Resolution?.none)
                ForEach(resolutionChoices, id: \.self) { resolution in
                    Text(verbatim: resolution.description).tag(Optional(resolution))
                }
            }
            Toggle("Play sound", isOn: $device.isSoundEnabled)
                .help("Plays the sound of the computer when the video capture device has an audio input with the same name.")
        } header: {
            Text("Screen")
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            refresh()
        }
        Section {
            Picker("Serial Port", selection: $device.serialPortPath) {
                if device.serialPortPath == nil {
                    Text("None").tag(String?.none)
                }
                ForEach(serialPorts) { port in
                    Text(port.name).tag(Optional(port.path))
                }
                if let path = device.serialPortPath, !serialPorts.contains(where: { $0.path == path }) {
                    Text(notConnectedLabel(path)).tag(Optional(path))
                }
            }
            Picker("Baud Rate", selection: $device.serialBaudRate) {
                ForEach(baudRateChoices, id: \.self) { baudRate in
                    Text(verbatim: String(baudRate)).tag(baudRate)
                }
            }
        } header: {
            Text("Keyboard and Mouse")
        } footer: {
            Text("NanoKVM-USB uses a baud rate of 57600.")
        }
        Section {
            Button {
                refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
    }

    private var videoDeviceID: Binding<String?> {
        Binding {
            device.videoDeviceID
        } set: { newValue in
            device.videoDeviceID = newValue
            device.videoDeviceName = videoDevices.first(where: { $0.id == newValue })?.name
            device.videoResolution = nil
            refreshResolutions(for: newValue)
        }
    }

    private var resolutionChoices: [UTMKVMCapture.Resolution] {
        if let resolution = device.videoResolution, !resolutions.contains(resolution) {
            return resolutions + [resolution]
        } else {
            return resolutions
        }
    }

    private var baudRateChoices: [Int] {
        if Self.baudRates.contains(device.serialBaudRate) {
            return Self.baudRates
        } else {
            return Self.baudRates + [device.serialBaudRate]
        }
    }

    private func notConnectedLabel(_ name: String) -> String {
        String.localizedStringWithFormat(NSLocalizedString("%@ (not connected)", comment: "VMConfigKVMDevicesView"), name)
    }

    private func refresh() {
        videoDevices = UTMKVMCapture.availableVideoDevices()
        serialPorts = UTMKVMSerialPort.availablePorts()
        if isPickingOnlyDevices {
            if device.videoDeviceID == nil, videoDevices.count == 1 {
                videoDeviceID.wrappedValue = videoDevices[0].id
            }
            if device.serialPortPath == nil, serialPorts.count == 1 {
                device.serialPortPath = serialPorts[0].path
            }
        }
        refreshResolutions(for: device.videoDeviceID)
    }

    private func refreshResolutions(for videoDeviceID: String?) {
        if let videoDeviceID = videoDeviceID, let videoDevice = UTMKVMCapture.videoDevice(withID: videoDeviceID) {
            resolutions = UTMKVMCapture.resolutions(of: videoDevice)
        } else {
            resolutions = []
        }
    }
}

struct VMConfigKVMDevicesView_Previews: PreviewProvider {
    @State static private var device = UTMKVMConfigurationDevice()

    static var previews: some View {
        VMConfigKVMDevicesView(device: $device)
    }
}
