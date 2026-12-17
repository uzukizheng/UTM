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

import CoreGraphics
import CoreVideo

/// Gives a UTM Remote display the picture of a computer behind a USB KVM, and sends that computer the client's
/// keyboard and pointer.
@MainActor
final class UTMKVMRemoteDisplay: UTMAppleRemoteDisplayProvider {
    /// Points of a trackpad scroll that make one step of the wheel.
    private static let pointsPerScrollStep = 12.0

    private let capture: @MainActor () -> UTMKVMCapture?
    private let device: @MainActor () -> UTMKVMDevice?
    private var scrollRemainder = 0.0

    /// - Parameters:
    ///   - capture: The picture of the computer while connected
    ///   - device: The keyboard and pointer of the computer while connected
    init(capture: @escaping @MainActor () -> UTMKVMCapture?, device: @escaping @MainActor () -> UTMKVMDevice?) {
        self.capture = capture
        self.device = device
    }

    func remoteDisplayFrame(source: UTMAppleRemoteDisplaySource) -> UTMAppleRemoteDisplayFrame? {
        // the capture's own buffers are the only source, which needs no redraw
        guard let picture = capture()?.latestPicture() else {
            return nil
        }
        return UTMAppleRemoteDisplayFrame(pixelBuffer: picture.buffer, source: .surface, generation: picture.generation)
    }

    func remoteDisplayDiagnostics() -> [String: Any] {
        var info: [String: Any] = ["kvm": capture()?.diagnostics() ?? "not connected"]
        info["serialPort"] = device()?.path ?? "not connected"
        return info
    }

    func sendRemotePointer(at point: CGPoint, buttons: Int) -> Bool {
        guard let device = device() else {
            return false
        }
        device.movePointer(x: point.x, y: point.y)
        // left, right and middle, which the device presses or releases only when they change
        for button in 0..<3 {
            device.setButton(button, isPressed: buttons & (1 << button) != 0)
        }
        return true
    }

    func sendRemoteScroll(deltaX: Double, deltaY: Double, isLines: Bool) -> Bool {
        guard let device = device() else {
            return false
        }
        // the computer's wheel only turns up and down
        scrollRemainder += isLines ? deltaY : deltaY / Self.pointsPerScrollStep
        let steps = Int(scrollRemainder.rounded(.towardZero))
        scrollRemainder -= Double(steps)
        device.scroll(by: steps)
        return true
    }

    func sendKey(_ keyCode: UInt16, isDown: Bool) -> Bool {
        guard let device = device(), let usage = UTMKVMKeyMap.usage(forKeyCode: keyCode) else {
            return false
        }
        device.setKey(usage, isPressed: isDown)
        return true
    }

    func sendMouseClick(at point: CGPoint, button: Int) -> Bool {
        guard let device = device(), let resolution = capture()?.resolution, resolution.width > 0, resolution.height > 0 else {
            return false
        }
        device.movePointer(x: point.x / Double(resolution.width), y: point.y / Double(resolution.height))
        device.setButton(button, isPressed: true)
        device.setButton(button, isPressed: false)
        return true
    }
}

extension UTMKVMVirtualMachine: UTMRemoteDisplayableVirtualMachine {
    @MainActor var remoteDisplayProvider: UTMAppleRemoteDisplayProvider? {
        state == .started ? remoteDisplay : nil
    }

    /// The computer's sound from the KVM's audio input, so that a client hears the machine it shows.
    @MainActor func makeRemoteAudioSource(bitrate: Int) throws -> UTMRemoteAudioSource? {
        guard let capture = capture, let format = capture.soundFormat else {
            throw UTMKVMVirtualMachineError.soundUnavailable
        }
        let listenerID = UUID()
        return try UTMKVMRemoteAudio(sampleRate: format.sampleRate, channels: format.channels, bitrate: bitrate) { [weak capture] handler in
            capture?.setSoundHandler(handler, for: listenerID)
        }
    }
}
