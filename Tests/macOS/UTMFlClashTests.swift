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
        var network = adapter(URL(fileURLWithPath: "/private/profile.yaml"))
        network.flClashSelections = ["Region": "Tokyo"]
        let data = try PropertyListEncoder().encode(network)
        let restored = try PropertyListDecoder().decode(UTMAppleConfigurationNetwork.self, from: data)
        XCTAssertEqual(restored.mode, .flClash)
        XCTAssertNil(restored.flClashProfileURL)
        XCTAssertTrue(restored.flClashSelections.isEmpty)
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
        config.networks[0].flClashSelections = ["Region": "Tokyo"]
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
        XCTAssertEqual(vm.config.networks.first?.flClashSelections, ["Region": "Tokyo"])
        XCTAssertEqual(vm.registryEntry.flClashSelections, ["Region": "Tokyo"])
        vm.config.networks.append(.init())
        XCTAssertThrowsError(try vm.config.appleVZConfiguration(forValidation: true))
        vm.config.networks = [.init()]
        try await vm.save()
        XCTAssertNil(vm.registryEntry.flClashProfile)
        XCTAssertTrue(vm.registryEntry.flClashSelections.isEmpty)
        if #available(macOS 27, *) {
            XCTAssertTrue(vm.hasUsbRedirection)
        }
    }

    func testPreviewAndLiveSwitchArePerVM() async throws {
        let yaml = """
        proxies:
          - {name: Tokyo, type: socks5, server: 127.0.0.1, port: 18081}
          - {name: 雅加达, type: socks5, server: 127.0.0.1, port: 18082}
        proxy-groups:
          - {name: Region, type: select, proxies: [Tokyo, 雅加达, DIRECT]}
          - {name: Media, type: select, proxies: [Region, REJECT]}
        rules:
          - MATCH,Region
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(yaml.utf8).write(to: url)
        let groups = try await UTMFlClashNetwork.preview(url)
        XCTAssertEqual(groups.map(\.name), ["Region", "Media"])
        XCTAssertEqual(groups.first?.nodes.map(\.name), ["Tokyo", "雅加达", "DIRECT"])
        var a = adapter(url)
        a.flClashSelections["Region"] = "雅加达"
        let first = try await UTMFlClashNetwork.start(for: [a])
        let second = try await UTMFlClashNetwork.start(for: [adapter(url)])
        let before = try await first?.groups()
        XCTAssertEqual(before?.first?.current, "雅加达")
        let updated = try await first?.select(group: "Region", node: "DIRECT", reconnect: false)
        XCTAssertEqual(updated?.first?.current, "DIRECT")
        let other = try await second?.groups()
        XCTAssertEqual(other?.first?.current, "Tokyo")
        do {
            _ = try await first?.select(group: "Region", node: "invalid", reconnect: true)
            XCTFail("Invalid selection should fail")
        } catch let error as UTMFlClashError {
            XCTAssertEqual(error, .rejectedSelection)
        }
        let after = try await first?.groups()
        XCTAssertEqual(after?.first?.current, "DIRECT")
        XCTAssertEqual(try Data(contentsOf: url), Data(yaml.utf8))
        a.setFlClashProfile(url.appendingPathExtension("other"))
        XCTAssertTrue(a.flClashSelections.isEmpty)
    }

    func testMissingSavedNodeCannotSilentlySelectDirect() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("proxy-groups:\n  - {name: Region, type: select, proxies: [DIRECT]}\nrules:\n  - MATCH,Region".utf8).write(to: url)
        var network = adapter(url)
        network.flClashSelections = ["Region": "removed"]
        do {
            _ = try await UTMFlClashNetwork.start(for: [network])
            XCTFail("Do not fall back to the first group member")
        } catch let error as UTMFlClashError {
            XCTAssertEqual(error, .staleSelection)
        }
    }
}
