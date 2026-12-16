// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
import Virtualization
@testable import UTM

final class UTMFlClashTests: XCTestCase {
    private func adapter(_ url: URL? = nil) -> UTMAppleConfigurationNetwork {
        var network = UTMAppleConfigurationNetwork()
        network.mode = .flClash
        network.flClashProfileURL = url
        return network
    }

    func testExclusiveAdapterAndMissingProfile() throws {
        let network = adapter(URL(fileURLWithPath: "/test.yaml"))
        XCTAssertThrowsError(try UTMAppleConfigurationNetwork.flClashAdapter(in: [adapter()]))
        for mode in UTMAppleConfigurationNetwork.NetworkMode.allCases {
            var other = network
            other.mode = mode
            XCTAssertThrowsError(try UTMAppleConfigurationNetwork.flClashAdapter(in: [other, network]))
        }
        XCTAssertNil(try UTMAppleConfigurationNetwork.flClashAdapter(in: [.init(), .init()]))
    }

    func testProfileStaysOutOfExportedConfiguration() throws {
        let network = adapter(URL(fileURLWithPath: "/private/profile.yaml"))
        let data = try PropertyListEncoder().encode(network)
        let restored = try PropertyListDecoder().decode(UTMAppleConfigurationNetwork.self, from: data)
        XCTAssertEqual(restored.mode, .flClash)
        XCTAssertNil(restored.flClashProfileURL)
        XCTAssertThrowsError(try UTMAppleConfigurationNetwork.flClashAdapter(in: [restored]))
    }

    @MainActor func testOnlyLiveNetworkGetsSocket() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("rules:\n  - MATCH,REJECT\n".utf8).write(to: url)
        let entry = UTMRegistryEntry(uuid: UUID(), name: "test", path: "/test.utm")
        entry.flClashProfile = try UTMRegistryEntry.File(url: url, isReadOnly: true)
        let saved = try PropertyListEncoder().encode(entry)
        let loaded = try PropertyListDecoder().decode(UTMRegistryEntry.self, from: saved)
        let network = adapter(try XCTUnwrap(loaded.flClashProfile?.url))
        XCTAssertNil(try network.vzNetworking(forValidation: true)?.attachment)
        XCTAssertThrowsError(try network.vzNetworking(forValidation: false))
        let session = try await UTMFlClashNetwork.start(for: [network])
        let live = try network.vzNetworking(forValidation: false, flClash: session)
        let attachment = try XCTUnwrap(live?.attachment as? VZFileHandleNetworkDeviceAttachment)
        XCTAssertGreaterThanOrEqual(attachment.fileHandle.fileDescriptor, 0)
        let shared = UTMAppleConfigurationNetwork()
        XCTAssertTrue(try shared.vzNetworking(forValidation: false)?.attachment is VZNATNetworkDeviceAttachment)
    }

    func testBadProfileCannotStart() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        for profile in ["", "rules: [", "rules:\n  - MATCH,MissingProxy", "mode: direct\nrules:\n  - MATCH,DIRECT"] {
            try Data(profile.utf8).write(to: url)
            do {
                _ = try await UTMFlClashNetwork.start(for: [adapter(url)])
                XCTFail("An invalid profile started a network")
            } catch let error as UTMFlClashError {
                XCTAssertEqual(error, profile.isEmpty ? .missingProfile : .invalidProfile)
            }
        }
    }

    @MainActor func testSaveReloadAndSwitchBack() async throws {
        try XCTSkipUnless(VZVirtualMachine.isSupported)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let package = root.appendingPathComponent("test.utm")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("test.yaml")
        try Data("rules:\n  - MATCH,REJECT\n".utf8).write(to: profile)
        let config = UTMAppleConfiguration()
        config.information.name = "test"
        config.system.boot = try UTMAppleConfigurationBoot(for: .linux)
        config.networks = [adapter(profile)]
        let vm = try UTMAppleVirtualMachine(packageUrl: package, configuration: config)
        defer {
            UTMRegistry.shared.remove(entry: vm.registryEntry)
            UTMRegistry.shared.sync()
        }
        try await vm.save()
        try vm.reload(from: package)
        XCTAssertFalse(vm.hasUsbRedirection)
        XCTAssertTrue(vm.registryEntry.flClashProfile?.isReadOnly == true)
        XCTAssertEqual(vm.config.networks.first?.flClashProfileURL?.lastPathComponent, "test.yaml")
        vm.config.networks.append(.init())
        XCTAssertThrowsError(try vm.config.appleVZConfiguration(forValidation: true))
        vm.config.networks = [.init()]
        try await vm.save()
        XCTAssertNil(vm.registryEntry.flClashProfile)
        if #available(macOS 27, *) {
            XCTAssertTrue(vm.hasUsbRedirection)
        }
    }
}
