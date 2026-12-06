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
import Carbon.HIToolbox
import SwiftUI
import ViewInspector
import XCTest
@testable import UTM

/// The serial protocol of a USB KVM, checked against the vectors of the NanoKVM-USB's own implementation
/// (`packages/core/src/device/__tests__/proto.test.ts`).
final class UTMKVMProtocolTests: XCTestCase {
    func testGetInfoPacket() {
        XCTAssertEqual(UTMKVMPacket.getInfo.bytes, [0x57, 0xab, 0x00, 0x01, 0x00, 0x03])
    }

    func testChecksumCoversEveryByteBeforeIt() {
        // 0x57 + 0xab + 0x01 + 0x02 + 0x03 + 1 + 2 + 3 = 0x110
        let packet = UTMKVMPacket(command: 0x02, payload: [1, 2, 3], address: 0x01)
        XCTAssertEqual(packet.bytes, [0x57, 0xab, 0x01, 0x02, 0x03, 1, 2, 3, 0x0e])
    }

    func testKeyboardPacket() {
        var report = UTMKVMKeyboardReport()
        report.press(UTMKVMKeyMap.leftControl)
        report.press(0x04)
        XCTAssertEqual(UTMKVMPacket.keyboard(report).bytes, [0x57, 0xab, 0x00, 0x02, 0x08, 0x01, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x11])
    }

    func testAbsolutePointerPacket() {
        let report = UTMKVMPointerReport(buttons: 0x01, x: 0x0123, y: 0x0fff, wheel: -1)
        XCTAssertEqual(report.bytes, [0x02, 0x01, 0x23, 0x01, 0xff, 0x0f, 0xff])
        XCTAssertEqual(UTMKVMPacket.pointer(report).bytes.prefix(5), [0x57, 0xab, 0x00, 0x04, 0x07])
    }

    func testParserReadsAPacketAfterNoise() {
        var parser = UTMKVMPacketParser()
        let reply = UTMKVMPacket(command: 0x82, payload: [0x00])
        XCTAssertEqual(parser.append([0xff, 0x00, 0x57] + reply.bytes), [reply])
    }

    func testParserWaitsForTheRestOfAPacket() {
        var parser = UTMKVMPacketParser()
        let reply = UTMKVMPacket(command: 0x81, payload: [0x30, 0x01, 0x02, 0, 0, 0, 0, 0])
        let bytes = reply.bytes
        XCTAssertEqual(parser.append(bytes[0..<1]), [])
        XCTAssertEqual(parser.append(bytes[1..<7]), [])
        XCTAssertEqual(parser.append(bytes[7...]), [reply])
    }

    func testParserSkipsABadChecksumAndFindsTheNextPacket() {
        var parser = UTMKVMPacketParser()
        var bad = UTMKVMPacket.getInfo.bytes
        bad[bad.count - 1] ^= 0xff
        let good = UTMKVMPacket(command: 0x84, payload: [0x00])
        XCTAssertEqual(parser.append(bad + good.bytes), [good])
    }

    func testParserRejectsAnImpossibleLength() {
        var parser = UTMKVMPacketParser()
        let good = UTMKVMPacket(command: 0x82, payload: [0x00])
        XCTAssertEqual(parser.append([0x57, 0xab, 0x00, 0x81, 0xff] + good.bytes), [good])
    }

    func testDeviceInfo() throws {
        let info = try XCTUnwrap(UTMKVMDeviceInfo(payload: [0x32, 0x01, 0b110, 0, 0, 0, 0, 0]))
        XCTAssertEqual(info.version, "1.2")
        XCTAssertTrue(info.isTargetConnected)
        XCTAssertFalse(info.isNumLockOn)
        XCTAssertTrue(info.isCapsLockOn)
        XCTAssertTrue(info.isScrollLockOn)
        XCTAssertEqual(UTMKVMDeviceInfo(payload: [0x3c, 0x00, 0x00])?.version, "2.2")
        XCTAssertNil(UTMKVMDeviceInfo(payload: [0x2f, 0x00, 0x00]))
    }

    func testKeyboardReportKeepsSixKeysInOrder() {
        var report = UTMKVMKeyboardReport()
        for usage: UInt8 in 0x04...0x09 {
            XCTAssertTrue(report.press(usage))
        }
        XCTAssertFalse(report.press(0x0a), "a seventh key must be dropped")
        XCTAssertFalse(report.press(0x04), "a held key must not be added twice")
        XCTAssertTrue(report.press(UTMKVMKeyMap.rightGUI))
        XCTAssertEqual(report.bytes, [0x80, 0x00, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09])
        XCTAssertTrue(report.release(0x05))
        XCTAssertEqual(report.bytes, [0x80, 0x00, 0x04, 0x06, 0x07, 0x08, 0x09, 0x00])
        XCTAssertTrue(report.releaseKeys())
        XCTAssertEqual(report.bytes, [0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertTrue(report.releaseAll())
        XCTAssertTrue(report.isEmpty)
        XCTAssertFalse(report.releaseAll())
    }

    func testPointerCoordinates() {
        XCTAssertEqual(UTMKVMPointerReport.coordinate(0), 0)
        XCTAssertEqual(UTMKVMPointerReport.coordinate(1), 4095)
        XCTAssertEqual(UTMKVMPointerReport.coordinate(0.5), 2048)
        XCTAssertEqual(UTMKVMPointerReport.coordinate(-0.2), 0)
        XCTAssertEqual(UTMKVMPointerReport.coordinate(1.7), 4095)
        XCTAssertEqual(UTMKVMPointerReport.coordinate(.nan), 0)
        XCTAssertEqual(UTMKVMPointerReport.buttonBit(for: 0), 0x01)
        XCTAssertEqual(UTMKVMPointerReport.buttonBit(for: 1), 0x02)
        XCTAssertEqual(UTMKVMPointerReport.buttonBit(for: 2), 0x04)
        XCTAssertNil(UTMKVMPointerReport.buttonBit(for: 5))
    }

    func testKeyMap() {
        XCTAssertEqual(UTMKVMKeyMap.usage(forKeyCode: UInt16(kVK_ANSI_A)), 0x04)
        XCTAssertEqual(UTMKVMKeyMap.usage(forKeyCode: UInt16(kVK_Return)), 0x28)
        XCTAssertEqual(UTMKVMKeyMap.usage(forKeyCode: UInt16(kVK_ForwardDelete)), 0x4c)
        XCTAssertEqual(UTMKVMKeyMap.usage(forKeyCode: UInt16(kVK_Help)), 0x49, "Help is where Insert is")
        XCTAssertEqual(UTMKVMKeyMap.usage(forKeyCode: UInt16(kVK_Command)), UTMKVMKeyMap.leftGUI)
        XCTAssertEqual(UTMKVMKeyMap.usage(forKeyCode: UInt16(kVK_RightOption)), UTMKVMKeyMap.rightAlt)
        XCTAssertNil(UTMKVMKeyMap.usage(forKeyCode: UInt16(kVK_Function)))
    }
}

/// A KVM's configuration as it is saved in the package.
@MainActor
final class UTMKVMConfigurationTests: XCTestCase {
    private var packageDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        packageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("UTMKVMConfigurationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let packageDirectory = packageDirectory {
            try? FileManager.default.removeItem(at: packageDirectory)
        }
        try super.tearDownWithError()
    }

    func testSavedConfigurationLoadsAsAKVM() async throws {
        let config = UTMKVMConfiguration()
        config.information.name = "Server"
        config.device.videoDeviceID = "0x1400000359f3302"
        config.device.videoDeviceName = "NanoKVM-USB"
        config.device.videoResolution = UTMKVMCapture.Resolution(width: 1280, height: 720)
        config.device.isSoundEnabled = false
        config.device.serialPortPath = "/dev/cu.usbserial-1420"
        config.device.serialBaudRate = 115200
        let package = packageDirectory.appendingPathComponent("Server.utm", isDirectory: true)
        try await config.save(to: package)
        let plist = try XCTUnwrap(NSDictionary(contentsOf: package.appendingPathComponent("config.plist")) as? [String: Any])
        XCTAssertEqual(plist["Backend"] as? String, "KVM")
        let loaded = try XCTUnwrap(try UTMKVMConfiguration.load(from: package) as? UTMKVMConfiguration)
        XCTAssertEqual(loaded.information.name, "Server")
        XCTAssertEqual(loaded.information.uuid, config.information.uuid)
        XCTAssertEqual(loaded.device, config.device)
    }

    func testMissingSettingsHaveDefaults() throws {
        let plist: [String: Any] = [
            "Backend": "KVM",
            "ConfigurationVersion": 4,
            "Information": ["Name": "Old", "IconCustom": false, "UUID": UUID().uuidString],
            "KVM": [String: Any](),
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let config = try PropertyListDecoder().decode(UTMKVMConfiguration.self, from: data)
        XCTAssertNil(config.device.videoDeviceID)
        XCTAssertNil(config.device.serialPortPath)
        XCTAssertTrue(config.device.isSoundEnabled)
        XCTAssertEqual(config.device.serialBaudRate, 57600)
    }

    func testOtherBackendIsNotAKVM() throws {
        let plist: [String: Any] = ["Backend": "QEMU", "ConfigurationVersion": 4]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        XCTAssertThrowsError(try PropertyListDecoder().decode(UTMKVMConfiguration.self, from: data))
    }
}

/// A pseudo terminal standing in for a KVM's serial port.
///
/// The sandbox of the test host lets the controlling end of a pseudo terminal be set up, as UTM does for the serial
/// ports of Apple virtual machines, but not its terminal end. The device gets the controlling end and the test plays the
/// KVM on the terminal end, which shares its settings.
final class UTMKVMPseudoTerminal {
    private var controllerFD: Int32 = -1
    private var terminalFD: Int32 = -1
    let path: String

    init() throws {
        var name = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard openpty(&controllerFD, &terminalFD, &name, nil, nil) == 0 else {
            throw XCTSkip("Cannot create a pseudo terminal: \(String(cString: strerror(errno)))")
        }
        path = String(cString: name)
    }

    deinit {
        if controllerFD >= 0 {
            close(controllerFD)
        }
        closeTerminal()
    }

    /// A device on the controlling end.
    func makeDevice(onDisconnect: @escaping @Sendable (Error) -> Void = { _ in }) throws -> UTMKVMDevice {
        let port = try UTMKVMSerialPort(fileDescriptor: dup(controllerFD), path: path, baudRate: 57600)
        return UTMKVMDevice(port: port, onDisconnect: onDisconnect)
    }

    /// Reads what the device wrote until there are `count` bytes or nothing more comes.
    func read(count: Int, timeout: TimeInterval = 2) -> [UInt8] {
        var bytes: [UInt8] = []
        let deadline = Date(timeIntervalSinceNow: timeout)
        while bytes.count < count && Date() < deadline {
            var request = pollfd(fd: terminalFD, events: Int16(POLLIN), revents: 0)
            guard poll(&request, 1, 50) > 0 else {
                continue
            }
            var buffer = [UInt8](repeating: 0, count: 512)
            let read = Darwin.read(terminalFD, &buffer, buffer.count)
            if read > 0 {
                bytes += buffer[0..<read]
            }
        }
        return bytes
    }

    /// Reads what the device wrote until nothing more comes.
    func readAll() -> [UInt8] {
        var bytes: [UInt8] = []
        while true {
            let more = read(count: 4096, timeout: 0.3)
            if more.isEmpty {
                return bytes
            }
            bytes += more
        }
    }

    /// The packets the device wrote until nothing more comes.
    func readPackets() -> [UTMKVMPacket] {
        var parser = UTMKVMPacketParser()
        return parser.append(readAll())
    }

    /// Writes as the KVM would.
    func write(_ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { buffer in
            Darwin.write(terminalFD, buffer.baseAddress, buffer.count)
        }
    }

    /// Takes the KVM end away, as when the KVM is unplugged.
    func closeTerminal() {
        if terminalFD >= 0 {
            close(terminalFD)
        }
        terminalFD = -1
    }
}

/// The keyboard and pointer sent through a serial port.
final class UTMKVMDeviceTests: XCTestCase {
    private var terminal: UTMKVMPseudoTerminal!

    override func setUpWithError() throws {
        try super.setUpWithError()
        terminal = try UTMKVMPseudoTerminal()
    }

    override func tearDown() {
        terminal = nil
        super.tearDown()
    }

    private func read(count: Int, timeout: TimeInterval = 2) -> [UInt8] {
        terminal.read(count: count, timeout: timeout)
    }

    private func readAll() -> [UInt8] {
        terminal.readAll()
    }

    private func write(_ bytes: [UInt8]) {
        terminal.write(bytes)
    }

    private func makeDevice(onDisconnect: @escaping @Sendable (Error) -> Void = { _ in }) throws -> UTMKVMDevice {
        try terminal.makeDevice(onDisconnect: onDisconnect)
    }

    private func packets(in bytes: [UInt8]) -> [UTMKVMPacket] {
        var parser = UTMKVMPacketParser()
        return parser.append(bytes)
    }

    func testKeysAreSentInOrderAndReleasedOnClose() throws {
        let device = try makeDevice()
        device.setKey(UTMKVMKeyMap.leftControl, isPressed: true)
        device.setKey(UTMKVMKeyMap.leftAlt, isPressed: true)
        device.setKey(0x4c, isPressed: true)
        device.setKey(0x4c, isPressed: true) // already held: nothing is sent
        device.close()
        var report = UTMKVMKeyboardReport()
        var expected: [UInt8] = []
        report.press(UTMKVMKeyMap.leftControl)
        expected += UTMKVMPacket.keyboard(report).bytes
        report.press(UTMKVMKeyMap.leftAlt)
        expected += UTMKVMPacket.keyboard(report).bytes
        report.press(0x4c)
        expected += UTMKVMPacket.keyboard(report).bytes
        report.releaseAll()
        expected += UTMKVMPacket.keyboard(report).bytes
        XCTAssertEqual(read(count: expected.count), expected)
        XCTAssertEqual(read(count: 1, timeout: 0.2), [], "nothing must follow the release")
    }

    func testShortcutIsPressedAndReleasedInReverse() throws {
        let device = try makeDevice()
        device.pressAndRelease([UTMKVMKeyMap.leftControl, UTMKVMKeyMap.leftAlt, 0x4c])
        let modifiers = packets(in: read(count: 6 * 14)).map { $0.payload[0] }
        XCTAssertEqual(modifiers, [0x01, 0x05, 0x05, 0x05, 0x01, 0x00])
        device.close()
    }

    func testMovesAreCoalescedAndAClickHappensWhereThePointerIs() throws {
        let device = try makeDevice()
        for step in 0...100 {
            device.movePointer(x: Double(step) / 100, y: 0.25)
        }
        device.setButton(0, isPressed: true)
        device.setButton(0, isPressed: false)
        device.close()
        let reports = packets(in: readAll())
        XCTAssertTrue(reports.allSatisfy { $0.command == UTMKVMCommand.sendAbsolutePointer.rawValue })
        XCTAssertLessThanOrEqual(reports.count, 103)
        let pointers = reports.map { UTMKVMPointerReport(buttons: $0.payload[1], x: UInt16($0.payload[2]) | UInt16($0.payload[3]) << 8, y: UInt16($0.payload[4]) | UInt16($0.payload[5]) << 8, wheel: 0) }
        let press = try XCTUnwrap(pointers.firstIndex { $0.buttons == 0x01 })
        XCTAssertEqual(pointers[press].x, 4095, "the click must come after the last move")
        XCTAssertEqual(pointers[press].y, UTMKVMPointerReport.coordinate(0.25))
        XCTAssertEqual(pointers.last?.buttons, 0x00)
        XCTAssertEqual(pointers[..<press].last?.x, 4095)
    }

    func testDeviceInfoIsReadFromTheReply() async throws {
        let device = try makeDevice()
        let reply = UTMKVMPacket(command: UTMKVMCommand.getInfo.rawValue | UTMKVMPacket.replyFlag, payload: [0x31, 0x01, 0b010, 0, 0, 0, 0, 0])
        async let info = device.info(timeout: 2)
        XCTAssertEqual(read(count: 6), UTMKVMPacket.getInfo.bytes)
        // an acknowledgement of another command comes first
        write(UTMKVMPacket(command: 0x82, payload: [0x00]).bytes + reply.bytes)
        let answer = await info
        XCTAssertEqual(answer?.version, "1.1")
        XCTAssertEqual(answer?.isTargetConnected, true)
        XCTAssertEqual(answer?.isCapsLockOn, true)
        device.close()
    }

    func testDeviceInfoTimesOutWithoutAReply() async throws {
        let device = try makeDevice()
        let answer = await device.info(timeout: 0.2)
        XCTAssertNil(answer)
        device.close()
    }

    func testLosingThePortIsReported() throws {
        let disconnected = expectation(description: "the device reported the lost port")
        let device = try makeDevice { _ in
            disconnected.fulfill()
        }
        terminal.closeTerminal()
        // a write notices the lost port too, if reading did not
        device.setKey(0x04, isPressed: true)
        wait(for: [disconnected], timeout: 5)
        device.close()
    }

    func testMissingPortFailsToOpen() {
        XCTAssertThrowsError(try UTMKVMDevice(path: "/dev/cu.UTMKVMTests-missing", baudRate: 57600) { _ in })
    }
}

/// Connecting to a KVM, as far as it goes without one plugged in.
@MainActor
final class UTMKVMVirtualMachineTests: XCTestCase {
    private var packageDirectory: URL!
    private var registryEntries: [UTMRegistryEntry] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        packageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("UTMKVMVirtualMachineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for entry in registryEntries {
            UTMRegistry.shared.remove(entry: entry)
        }
        UTMRegistry.shared.sync()
        registryEntries.removeAll()
        if let packageDirectory = packageDirectory {
            try? FileManager.default.removeItem(at: packageDirectory)
        }
        try super.tearDownWithError()
    }

    private func makeVM(with device: UTMKVMConfigurationDevice) throws -> UTMKVMVirtualMachine {
        let config = UTMKVMConfiguration()
        config.information.name = "KVM"
        config.device = device
        let package = packageDirectory.appendingPathComponent("KVM.utm", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let vm = try UTMKVMVirtualMachine(packageUrl: package, configuration: config)
        registryEntries.append(vm.registryEntry)
        return vm
    }

    func testStartingWithoutDevicesAsksForThem() async throws {
        let vm = try makeVM(with: UTMKVMConfigurationDevice())
        do {
            try await vm.start()
            XCTFail("started without a video capture device")
        } catch UTMKVMVirtualMachineError.videoDeviceNotSelected {
        }
        XCTAssertEqual(vm.state, .stopped)
    }

    func testStartingWithAnUnpluggedKVMNamesItsDevice() async throws {
        var device = UTMKVMConfigurationDevice()
        device.videoDeviceID = "UTMKVMTests-missing"
        device.videoDeviceName = "NanoKVM-USB"
        device.serialPortPath = "/dev/cu.UTMKVMTests-missing"
        let vm = try makeVM(with: device)
        do {
            try await vm.start()
            XCTFail("started without a video capture device")
        } catch UTMKVMVirtualMachineError.videoDeviceNotFound(let name) {
            XCTAssertEqual(name, "NanoKVM-USB")
        }
        XCTAssertEqual(vm.state, .stopped)
        // disconnecting what is not connected does nothing
        try await vm.stop(usingMethod: .request)
        XCTAssertEqual(vm.state, .stopped)
    }

    func testNothingToSaveOrPause() async throws {
        let vm = try makeVM(with: UTMKVMConfigurationDevice())
        XCTAssertNotNil(vm.snapshotUnsupportedError)
        XCTAssertFalse(UTMKVMVirtualMachine.capabilities.supportsSnapshots)
        XCTAssertFalse(UTMKVMVirtualMachine.capabilities.supportsProcessKill)
        do {
            try await vm.pause()
            XCTFail("a KVM paused")
        } catch UTMKVMVirtualMachineError.stateNotSaved {
        }
    }

    func testSavedPackageLoadsAsAKVM() async throws {
        let config = UTMKVMConfiguration()
        config.information.name = "Loaded"
        config.device.serialPortPath = "/dev/cu.usbserial-1420"
        let package = packageDirectory.appendingPathComponent("Loaded.utm", isDirectory: true)
        try await config.save(to: package)
        let data = try VMData(url: package)
        if let entry = data.registryEntry {
            registryEntries.append(entry)
        }
        let vm = try XCTUnwrap(data.wrapped as? UTMKVMVirtualMachine)
        XCTAssertEqual(vm.config.device.serialPortPath, "/dev/cu.usbserial-1420")
        XCTAssertEqual(data.detailsSystemTargetLabel, NSLocalizedString("USB KVM", comment: "VMData"))
    }
}

/// Creating a KVM in the wizard.
@MainActor
final class VMWizardKVMTests: XCTestCase {
    func testKVMButtonOpensTheKVMPage() throws {
        let state = VMWizardState()
        try VMWizardStartView(wizardState: state).inspect().find(ViewType.Button.self, containing: "USB KVM").tap()
        XCTAssertTrue(state.useKVM)
        XCTAssertEqual(state.currentPage, .kvm)
    }

    func testEmulatingAfterGoingBackIsNotAKVM() throws {
        let state = VMWizardState()
        state.useKVM = true
        try VMWizardStartView(wizardState: state).inspect().find(ViewType.Button.self, containing: "Emulate").tap()
        XCTAssertFalse(state.useKVM)
        XCTAssertEqual(state.currentPage, .operatingSystem)
    }

    func testKVMPageNeedsBothDevices() {
        let state = VMWizardState()
        state.useKVM = true
        state.pageHistory = [.kvm]
        state.next()
        XCTAssertEqual(state.currentPage, .kvm)
        XCTAssertNotNil(state.alertMessage, "no video capture device")
        state.alertMessage = nil
        state.kvmDevice.videoDeviceID = "0x1400000359f3302"
        state.next()
        XCTAssertEqual(state.currentPage, .kvm)
        XCTAssertNotNil(state.alertMessage, "no serial port")
        state.alertMessage = nil
        state.kvmDevice.serialPortPath = "/dev/cu.usbserial-1420"
        state.next()
        XCTAssertNil(state.alertMessage)
        XCTAssertEqual(state.currentPage, .summary)
    }

    func testWizardMakesAKVMConfiguration() throws {
        let state = VMWizardState()
        state.useKVM = true
        state.name = "Server"
        state.kvmDevice.videoDeviceID = "0x1400000359f3302"
        state.kvmDevice.serialPortPath = "/dev/cu.usbserial-1420"
        let config = try XCTUnwrap(try state.generateConfig() as? UTMKVMConfiguration)
        XCTAssertEqual(config.information.name, "Server")
        XCTAssertEqual(config.device, state.kvmDevice)
    }

    func testCreatedKVMIsListed() async throws {
        let storage = try TestStorage()
        let data = UTMData()
        let config = UTMKVMConfiguration()
        config.information.name = "Created KVM"
        let vm = try await data.create(config: config)
        XCTAssertTrue(vm.wrapped is UTMKVMVirtualMachine)
        XCTAssertTrue(data.virtualMachines.contains(vm))
        await storage.tearDown(data)
    }
}

/// The keyboard and mouse of the host, turned into reports by the view of a KVM's window.
@MainActor
final class VMKVMDisplayViewTests: XCTestCase {
    private var terminal: UTMKVMPseudoTerminal!
    private var device: UTMKVMDevice!
    private var view: VMKVMDisplayView!

    override func setUpWithError() throws {
        try super.setUpWithError()
        terminal = try UTMKVMPseudoTerminal()
        device = try terminal.makeDevice()
        // a 16:9 picture in a 4:3 view has bars of 37.5 points above and below
        view = VMKVMDisplayView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.pictureSize = CGSize(width: 1920, height: 1080)
        view.device = device
    }

    override func tearDown() {
        view.device = nil
        device.close()
        device = nil
        view = nil
        terminal = nil
        super.tearDown()
    }

    private func key(_ type: NSEvent.EventType, _ keyCode: Int, flags: UInt = 0, isARepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type,
                         location: .zero,
                         modifierFlags: NSEvent.ModifierFlags(rawValue: flags),
                         timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: 0,
                         context: nil,
                         characters: "",
                         charactersIgnoringModifiers: "",
                         isARepeat: isARepeat,
                         keyCode: UInt16(keyCode))!
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type,
                           location: point,
                           modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: 0,
                           context: nil,
                           eventNumber: 0,
                           clickCount: 1,
                           pressure: 1)!
    }

    private func scroll(_ amount: Int32, units: CGScrollEventUnit) -> NSEvent {
        NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: amount, wheel2: 0, wheel3: 0)!)!
    }

    /// Payloads of the keyboard reports written so far.
    private func keyboardReports() -> [[UInt8]] {
        terminal.readPackets().filter { $0.command == UTMKVMCommand.sendKeyboard.rawValue }.map(\.payload)
    }

    /// Pointer reports written so far.
    private func pointerReports() -> [UTMKVMPointerReport] {
        terminal.readPackets().filter { $0.command == UTMKVMCommand.sendAbsolutePointer.rawValue }.map { packet in
            let bytes = packet.payload
            return UTMKVMPointerReport(buttons: bytes[1], x: UInt16(bytes[2]) | UInt16(bytes[3]) << 8, y: UInt16(bytes[4]) | UInt16(bytes[5]) << 8, wheel: Int8(bitPattern: bytes[6]))
        }
    }

    private func keys(_ modifiers: UInt8, _ usages: UInt8...) -> [UInt8] {
        [modifiers, 0] + usages + [UInt8](repeating: 0, count: 6 - usages.count)
    }

    func testRepeatsAreLeftToTheComputer() {
        view.keyDown(with: key(.keyDown, kVK_ANSI_A))
        view.keyDown(with: key(.keyDown, kVK_ANSI_A, isARepeat: true))
        view.keyDown(with: key(.keyDown, kVK_ANSI_A, isARepeat: true))
        view.keyUp(with: key(.keyUp, kVK_ANSI_A))
        XCTAssertEqual(keyboardReports(), [keys(0, 0x04), keys(0)])
    }

    func testLeftAndRightModifiersAreTold() {
        let shift = NSEvent.ModifierFlags.shift.rawValue
        view.flagsChanged(with: key(.flagsChanged, kVK_Shift, flags: shift | 0x2))
        view.flagsChanged(with: key(.flagsChanged, kVK_RightShift, flags: shift | 0x2 | 0x4))
        view.flagsChanged(with: key(.flagsChanged, kVK_Shift, flags: shift | 0x4))
        view.flagsChanged(with: key(.flagsChanged, kVK_RightShift, flags: 0))
        view.flagsChanged(with: key(.flagsChanged, kVK_RightOption, flags: NSEvent.ModifierFlags.option.rawValue | 0x40))
        view.flagsChanged(with: key(.flagsChanged, kVK_RightOption, flags: 0))
        XCTAssertEqual(keyboardReports(), [keys(0x02), keys(0x22), keys(0x20), keys(0x00), keys(0x40), keys(0x00)])
    }

    func testCapsLockIsTappedOnlyWhenTheLockChanges() {
        let capsLock = NSEvent.ModifierFlags.capsLock.rawValue
        view.flagsChanged(with: key(.flagsChanged, kVK_CapsLock, flags: capsLock))
        view.flagsChanged(with: key(.flagsChanged, kVK_CapsLock, flags: capsLock))
        view.flagsChanged(with: key(.flagsChanged, kVK_CapsLock, flags: 0))
        XCTAssertEqual(keyboardReports(), [keys(0, 0x39), keys(0), keys(0, 0x39), keys(0)])
    }

    func testReleasingCommandReleasesTheKeysAppKitKept() {
        let command = NSEvent.ModifierFlags.command.rawValue
        view.flagsChanged(with: key(.flagsChanged, kVK_Command, flags: command | 0x8))
        view.keyDown(with: key(.keyDown, kVK_ANSI_C, flags: command | 0x8))
        // no key up for C arrives while Command is held
        view.flagsChanged(with: key(.flagsChanged, kVK_Command, flags: 0))
        XCTAssertEqual(keyboardReports(), [keys(0x08), keys(0x08, 0x06), keys(0x00, 0x06), keys(0x00)])
    }

    func testFnHasNoKey() {
        view.flagsChanged(with: key(.flagsChanged, kVK_Function, flags: NSEvent.ModifierFlags.function.rawValue))
        XCTAssertEqual(keyboardReports(), [])
    }

    func testPointerIsPlacedOnThePictureBetweenTheBars() {
        let cases: [(CGPoint, UInt16, UInt16)] = [
            (CGPoint(x: 200, y: 150), 2048, 2048), // center
            (CGPoint(x: 0, y: 262.5), 0, 0), // top left corner of the picture, as views count from the bottom
            (CGPoint(x: 400, y: 37.5), 4095, 4095), // bottom right corner
            (CGPoint(x: 100, y: 290), 1024, 0), // on the bar above the picture
        ]
        for (point, x, y) in cases {
            view.mouseMoved(with: mouse(.mouseMoved, at: point))
            let report = pointerReports().last
            XCTAssertEqual(report?.x, x, "x at \(point)")
            XCTAssertEqual(report?.y, y, "y at \(point)")
            XCTAssertEqual(report?.buttons, 0)
        }
    }

    func testButtonsArePressedWhereTheClickIs() {
        view.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 200, y: 150)))
        view.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 200, y: 150)))
        view.rightMouseDown(with: mouse(.rightMouseDown, at: CGPoint(x: 0, y: 262.5)))
        view.rightMouseUp(with: mouse(.rightMouseUp, at: CGPoint(x: 0, y: 262.5)))
        let reports = pointerReports()
        XCTAssertEqual(reports.map(\.buttons), [0x00, 0x01, 0x00, 0x00, 0x02, 0x00])
        XCTAssertEqual(reports[1].x, 2048)
        XCTAssertEqual(reports[4].x, 0)
        XCTAssertEqual(reports[4].y, 0)
    }

    func testScrollingTurnsTheWheel() {
        view.scrollWheel(with: scroll(1, units: .line))
        view.scrollWheel(with: scroll(-2, units: .line))
        // a trackpad's points add up to steps
        view.scrollWheel(with: scroll(6, units: .pixel))
        view.scrollWheel(with: scroll(6, units: .pixel))
        XCTAssertEqual(pointerReports().map(\.wheel), [1, -2, 1])
    }
}

/// The window of a KVM, before anything is connected.
@MainActor
final class VMDisplayKVMWindowControllerTests: XCTestCase {
    private var packageDirectory: URL!
    private var registryEntries: [UTMRegistryEntry] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        packageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("VMDisplayKVMWindowControllerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for entry in registryEntries {
            UTMRegistry.shared.remove(entry: entry)
        }
        UTMRegistry.shared.sync()
        if let packageDirectory = packageDirectory {
            try? FileManager.default.removeItem(at: packageDirectory)
        }
        try super.tearDownWithError()
    }

    func testWindowOffersOnlyToDisconnectAndClosesWithoutAsking() throws {
        let config = UTMKVMConfiguration()
        config.information.name = "Window KVM"
        let package = packageDirectory.appendingPathComponent("Window KVM.utm", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let vm = try UTMKVMVirtualMachine(packageUrl: package, configuration: config)
        registryEntries.append(vm.registryEntry)
        var isClosed = false
        let controller = VMDisplayKVMWindowController(vm: vm) {
            isClosed = true
        }
        let window = try XCTUnwrap(controller.window)
        XCTAssertEqual(window.title, "Window KVM")
        XCTAssertTrue(controller.displayView.subviews.first is VMKVMDisplayView)
        let menu = NSMenu()
        controller.updateStopButtonMenu(menu)
        XCTAssertEqual(menu.items.map(\.title), [NSLocalizedString("Disconnect", comment: "VMDisplayKVMWindowController")])
        XCTAssertTrue(controller.windowShouldClose(window))
        // the live and stopped looks, without a picture or devices
        controller.enterLive()
        controller.enterSuspended(isBusy: false)
        let shortcuts = NSMenu()
        controller.updateKeyboardShortcutMenu(shortcuts)
        XCTAssertGreaterThanOrEqual(shortcuts.items.count, 3, "the shortcuts, a separator and Edit")
        XCTAssertTrue(shortcuts.items[0].isEnabled, "Control-Option-Delete can be pressed through a KVM")
        controller.close()
        XCTAssertTrue(isClosed)
        XCTAssertEqual(vm.state, .stopped)
    }
}

/// A KVM's picture and input for UTM Remote.
@MainActor
final class UTMKVMRemoteDisplayTests: XCTestCase {
    private func makeBuffer(_ format: OSType, width: Int = 64, height: Int = 4, fill: UInt8, padding: UInt8) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        // rows longer than their pixels, as capture buffers often are
        let attributes: [CFString: Any] = [kCVPixelBufferBytesPerRowAlignmentKey: 256]
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes as CFDictionary, &created), kCVReturnSuccess)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer {
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }
        let isPlanar = CVPixelBufferIsPlanar(buffer)
        for plane in 0..<max(CVPixelBufferGetPlaneCount(buffer), 1) {
            let base = try XCTUnwrap(isPlanar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane) : CVPixelBufferGetBaseAddress(buffer))
            let bytesPerRow = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer)
            let rows = isPlanar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : height
            let pixels = isPlanar ? (plane == 0 ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidthOfPlane(buffer, plane) * 2) : width * 2
            XCTAssertGreaterThan(bytesPerRow, pixels, "the rows must have padding")
            for row in 0..<rows {
                memset(base + row * bytesPerRow, Int32(fill), pixels)
                memset(base + row * bytesPerRow + pixels, Int32(padding), bytesPerRow - pixels)
            }
        }
        return buffer
    }

    private func setByte(_ buffer: CVPixelBuffer, plane: Int, row: Int, column: Int, to value: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer {
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }
        let isPlanar = CVPixelBufferIsPlanar(buffer)
        let base = (isPlanar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane) : CVPixelBufferGetBaseAddress(buffer))!
        let bytesPerRow = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer)
        base.storeBytes(of: value, toByteOffset: row * bytesPerRow + column, as: UInt8.self)
    }

    func testSamePictureIgnoresRowPadding() throws {
        for format in [kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] {
            let picture = try makeBuffer(format, fill: 0x80, padding: 0x00)
            let other = try makeBuffer(format, fill: 0x80, padding: 0xff)
            XCTAssertTrue(UTMKVMCapture.isSamePicture(picture, other), "\(format)")
            setByte(other, plane: CVPixelBufferIsPlanar(other) ? 1 : 0, row: 1, column: 5, to: 0x81)
            XCTAssertFalse(UTMKVMCapture.isSamePicture(picture, other), "\(format): one changed byte")
        }
    }

    func testPicturesOfAnotherSizeOrFormatDiffer() throws {
        let picture = try makeBuffer(kCVPixelFormatType_422YpCbCr8, fill: 0x10, padding: 0)
        XCTAssertFalse(UTMKVMCapture.isSamePicture(picture, try makeBuffer(kCVPixelFormatType_422YpCbCr8, width: 32, fill: 0x10, padding: 0)))
        XCTAssertFalse(UTMKVMCapture.isSamePicture(picture, try makeBuffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, fill: 0x10, padding: 0)))
    }

    func testInputReachesTheSerialPort() throws {
        let terminal = try UTMKVMPseudoTerminal()
        let device = try terminal.makeDevice()
        let display = UTMKVMRemoteDisplay(capture: { nil }, device: { device })
        XCTAssertNil(display.remoteDisplayFrame(source: .automatic), "no picture without a capture")
        XCTAssertTrue(display.sendRemotePointer(at: CGPoint(x: 0.5, y: 0.25), buttons: 0))
        XCTAssertTrue(display.sendRemotePointer(at: CGPoint(x: 0.5, y: 0.25), buttons: 0b101))
        XCTAssertTrue(display.sendRemotePointer(at: CGPoint(x: 0.5, y: 0.25), buttons: 0))
        XCTAssertTrue(display.sendKey(UInt16(kVK_Shift), isDown: true))
        XCTAssertTrue(display.sendKey(UInt16(kVK_ANSI_A), isDown: true))
        XCTAssertTrue(display.sendKey(UInt16(kVK_ANSI_A), isDown: false))
        XCTAssertTrue(display.sendKey(UInt16(kVK_Shift), isDown: false))
        XCTAssertFalse(display.sendKey(UInt16(kVK_Function), isDown: true), "Fn has no key on the computer")
        XCTAssertTrue(display.sendRemoteScroll(deltaX: 0, deltaY: -2, isLines: true))
        XCTAssertTrue(display.sendRemoteScroll(deltaX: 30, deltaY: 6, isLines: false))
        XCTAssertTrue(display.sendRemoteScroll(deltaX: 0, deltaY: 6, isLines: false))
        XCTAssertFalse(display.sendMouseClick(at: .zero, button: 0), "a click needs the picture's size")
        device.close()
        let packets = terminal.readPackets()
        let pointers = packets.filter { $0.command == UTMKVMCommand.sendAbsolutePointer.rawValue }.map(\.payload)
        let keyboards = packets.filter { $0.command == UTMKVMCommand.sendKeyboard.rawValue }.map(\.payload)
        // moved there, left then middle pressed, left then middle released, then the wheel
        XCTAssertEqual(pointers.map { $0[1] }, [0x00, 0x01, 0x05, 0x04, 0x00, 0x00, 0x00])
        XCTAssertEqual(pointers.first.map { UInt16($0[2]) | UInt16($0[3]) << 8 }, 2048)
        XCTAssertEqual(pointers.first.map { UInt16($0[4]) | UInt16($0[5]) << 8 }, 1024)
        XCTAssertEqual(pointers.suffix(2).map { Int8(bitPattern: $0[6]) }, [-2, 1], "lines turn the wheel at once; points add up to a step")
        XCTAssertEqual(keyboards.map { Array($0.prefix(3)) }, [[0x02, 0, 0], [0x02, 0, 0x04], [0x02, 0, 0], [0x00, 0, 0]])
    }

    func testMachineGivesNoDisplayWhileStopped() throws {
        let package = FileManager.default.temporaryDirectory.appendingPathComponent("UTMKVMRemoteDisplayTests-\(UUID().uuidString).utm", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: package)
        }
        let vm = try UTMKVMVirtualMachine(packageUrl: package, configuration: UTMKVMConfiguration())
        defer {
            UTMRegistry.shared.remove(entry: vm.registryEntry)
        }
        XCTAssertNil(vm.remoteDisplayProvider)
        // as the server tells which machines to offer as streamed displays
        let wrapped: any UTMVirtualMachine = vm
        XCTAssertTrue(wrapped is any UTMRemoteDisplayableVirtualMachine, "UTM Remote streams a KVM the way it streams an Apple VM")
        let qemuPackage = package.deletingLastPathComponent().appendingPathComponent("UTMKVMRemoteDisplayTests-\(UUID().uuidString).utm", isDirectory: true)
        try FileManager.default.createDirectory(at: qemuPackage, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: qemuPackage)
        }
        let qemu: any UTMVirtualMachine = try UTMQemuVirtualMachine(packageUrl: qemuPackage, configuration: .testFixture(named: "QEMU"))
        defer {
            UTMRegistry.shared.remove(entry: qemu.registryEntry)
        }
        XCTAssertFalse(qemu is any UTMRemoteDisplayableVirtualMachine, "a QEMU VM is reached through SPICE")
    }
}

/// The sound of a KVM for UTM Remote: the sound of the machine the client shows, and no other.
final class UTMKVMRemoteAudioTests: XCTestCase {
    /// A buffer of the device's sound: interleaved 32-bit float, as a capture device may give it.
    private func soundBuffer(frames: Int, frequency: Double, sampleRate: Double = 48000, channels: Int = 2, start: Int) throws -> CMSampleBuffer {
        var stream = AudioStreamBasicDescription(mSampleRate: sampleRate,
                                                 mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                 mBytesPerPacket: UInt32(4 * channels),
                                                 mFramesPerPacket: 1,
                                                 mBytesPerFrame: UInt32(4 * channels),
                                                 mChannelsPerFrame: UInt32(channels),
                                                 mBitsPerChannel: 32,
                                                 mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &stream, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format), noErr)
        var samples = [Float](repeating: 0, count: frames * channels)
        for frame in 0..<frames {
            let value = Float(0.25 * sin(2 * Double.pi * frequency * Double(start + frame) / sampleRate))
            for channel in 0..<channels {
                samples[frame * channels + channel] = value
            }
        }
        let length = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block), noErr)
        _ = samples.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: length)
        }
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: frames, presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(sampleRate)), packetDescriptions: nil, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    func testSoundIsEncodedAsAACAndTheMacIsGivenItBack() throws {
        var handler: (@Sendable (CMSampleBuffer) -> Void)?
        var handlerChanges: [Bool] = []
        let audio = try UTMKVMRemoteAudio(sampleRate: 48000, channels: 2, bitrate: 128_000) { newHandler in
            handler = newHandler
            handlerChanges.append(newHandler != nil)
        }
        XCTAssertEqual(audio.sampleRate, 48000)
        XCTAssertEqual(audio.channels, 2)
        var packets: [Data] = []
        var magicCookie = Data()
        audio.onPackets = { newPackets, cookie in
            packets += newPackets
            magicCookie = cookie
        }
        try audio.start()
        let feed = try XCTUnwrap(handler, "the KVM's sound is taken while sent")
        for index in 0..<20 {
            feed(try soundBuffer(frames: 1024, frequency: 440, start: index * 1024))
        }
        XCTAssertGreaterThanOrEqual(packets.count, 15, "about one AAC packet per 1024 frames")
        XCTAssertFalse(magicCookie.isEmpty)
        // a second of silence: half of it is sent, the rest is not
        let sent = packets.count
        for index in 20..<67 {
            feed(try soundBuffer(frames: 1024, frequency: 0, start: index * 1024))
        }
        let skipped = try XCTUnwrap(audio.diagnostics["framesSkippedAsSilent"] as? Int)
        XCTAssertGreaterThan(skipped, 20_000)
        XCTAssertLessThan(packets.count - sent, 40)
        audio.stop()
        XCTAssertEqual(handlerChanges, [true, false], "stopping gives the Mac the sound back")
    }

    func testSoundOfAnotherRateIsConvertedForAAC() throws {
        let audio = try UTMKVMRemoteAudio(sampleRate: 96000, channels: 6, bitrate: 128_000) { _ in }
        XCTAssertEqual(audio.sampleRate, 48000)
        XCTAssertEqual(audio.channels, 2)
        let mono = try UTMKVMRemoteAudio(sampleRate: 44100, channels: 1, bitrate: 128_000) { _ in }
        XCTAssertEqual(mono.sampleRate, 44100)
        XCTAssertEqual(mono.channels, 1)
    }

    @MainActor
    func testStoppedKVMHasNoSoundToSend() throws {
        let package = FileManager.default.temporaryDirectory.appendingPathComponent("UTMKVMRemoteAudioTests-\(UUID().uuidString).utm", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: package)
        }
        let vm = try UTMKVMVirtualMachine(packageUrl: package, configuration: UTMKVMConfiguration())
        defer {
            UTMRegistry.shared.remove(entry: vm.registryEntry)
        }
        let displayable: any UTMRemoteDisplayableVirtualMachine = vm
        XCTAssertThrowsError(try displayable.makeRemoteAudioSource(bitrate: 128_000)) { error in
            guard case UTMKVMVirtualMachineError.soundUnavailable = error else {
                return XCTFail("\(error)")
            }
        }
    }

    @MainActor
    func testAppleVMSoundStaysWithVirtualization() throws {
        let package = FileManager.default.temporaryDirectory.appendingPathComponent("UTMKVMRemoteAudioTests-\(UUID().uuidString).utm", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: package)
        }
        let vm = try UTMAppleVirtualMachine(packageUrl: package, configuration: UTMAppleConfiguration())
        defer {
            UTMRegistry.shared.remove(entry: vm.registryEntry)
        }
        let displayable: any UTMRemoteDisplayableVirtualMachine = vm
        XCTAssertNil(try displayable.makeRemoteAudioSource(bitrate: 128_000), "an Apple VM's sound is recorded from Virtualization's processes")
    }
}
