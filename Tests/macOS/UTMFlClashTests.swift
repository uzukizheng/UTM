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

    @MainActor func testMonitorPlacementKeepsTheGuestClearOnEitherScreen() {
        let size = NSSize(width: 738, height: 552)
        let minimum = NSSize(width: 604, height: 452)
        for offset in [CGFloat(-1728), 0] {
            let screen = NSRect(x: offset, y: 26, width: 1728, height: 1000)
            for guest in [
                NSRect(x: offset + 20, y: 120, width: 800, height: 600),
                NSRect(x: offset + 990, y: 80, width: 720, height: 750),
                NSRect(x: offset + 20, y: 380, width: 1040, height: 600),
                NSRect(x: offset + 500, y: 50, width: 720, height: 440)
            ] {
                let frame = VMFlClashWindows.initialFrame(size: size, minimum: minimum, beside: guest, in: screen)
                XCTAssertTrue(screen.contains(frame))
                XCTAssertFalse(frame.intersects(guest))
                XCTAssertGreaterThanOrEqual(frame.width, minimum.width)
                XCTAssertGreaterThanOrEqual(frame.height, minimum.height)
            }
            let full = VMFlClashWindows.initialFrame(size: size, minimum: minimum, beside: screen, in: screen)
            XCTAssertTrue(screen.contains(full))
            XCTAssertEqual(full.size, size)
        }
    }

    func testFlClashSubnetSelectionAndManualConflicts() throws {
        typealias Subnet = UTMFlClashSubnet
        let nearby: [Subnet.Block] = [0xc0a81f00...0xc0a81fff, 0xc0a80100...0xc0a801ff]
        let initial = try Subnet.select(nil, avoiding: nearby)
        XCTAssertEqual(initial.cidr, "192.168.127.0/30")
        XCTAssertEqual(initial.gateway, "192.168.127.1")
        XCTAssertEqual(initial.guest, "192.168.127.2")
        let lan: Subnet.Block = 0xc0a87f00...0xc0a87fff
        let relocated = try Subnet.select(nil, avoiding: nearby + [lan])
        XCTAssertEqual(relocated.cidr, "192.168.128.0/30")
        XCTAssertEqual(relocated.gateway, "192.168.128.1")
        XCTAssertEqual(relocated.guest, "192.168.128.2")
        XCTAssertThrowsError(try Subnet.select(initial.cidr, avoiding: [lan])) {
            XCTAssertEqual($0 as? UTMFlClashError, .subnetConflict)
        }
        XCTAssertThrowsError(try Subnet.select(initial.cidr, avoiding: [0xc0a87f02...0xc0a87f02]))
        let manual = try Subnet.select("172.22.8.4/30", avoiding: [lan])
        XCTAssertEqual(manual.guest, "172.22.8.6")
        XCTAssertEqual(manual.gateway, "172.22.8.5")
        let blocks: [Subnet.Block] = [0xc0a80000...0xc0a8ffff, 0xac100000...0xac1fffff, 0x0a000000...0x0affffff]
        XCTAssertEqual(try Subnet.select(nil, avoiding: Array(blocks.prefix(1))).cidr, "172.16.0.0/30")
        XCTAssertEqual(try Subnet.select(nil, avoiding: Array(blocks.prefix(2))).cidr, "10.0.0.0/30")
        XCTAssertThrowsError(try Subnet.select(nil, avoiding: blocks)) {
            XCTAssertEqual($0 as? UTMFlClashError, .noFreeSubnet)
        }
        for invalid in ["", "0.0.0.0/30", "10.0.0.0/24", "10.0.0.1/30", "10.0.0.0", "172.32.0.0/30",
                        "192.168.127.256/30", "127.0.0.0/30", "198.18.0.0/30", "fd00::/30", "10.0.0.0/30/30"] {
            XCTAssertThrowsError(try Subnet.parse(invalid), invalid)
        }
    }

    func testFlClashSubnetParsesDarwinRoutesWithShortMasksAndSkipsVPNDefaults() throws {
        func route(_ ip: [UInt8], mask: [UInt8]) -> Data {
            var header = rt_msghdr()
            header.rtm_flags = RTF_UP
            header.rtm_addrs = RTA_DST | RTA_GATEWAY | RTA_NETMASK
            var payload: [UInt8] = [16, UInt8(AF_INET), 0, 0] + ip + Array(repeating: 0, count: 8)
            payload += [6, UInt8(AF_LINK), 0, 0, 0, 0, 0, 0]
            payload += [UInt8(4 + mask.count), 0, 0, 0] + mask
            while payload.count % 4 != 0 { payload.append(0) }
            header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + payload.count)
            return withUnsafeBytes(of: &header) { Data($0) } + Data(payload)
        }
        var dump = route([0, 0, 0, 0], mask: [])
        dump += route([128, 0, 0, 0], mask: [128])
        dump += route([0, 0, 0, 0], mask: [192]) // /2 split-default TUN route
        dump += route([192, 168, 127, 0], mask: [255, 255, 255])
        let occupied = try UTMFlClashSubnet.parseRoutes(dump)
        XCTAssertEqual(occupied, [0xc0a87f00...0xc0a87fff])
        XCTAssertThrowsError(try UTMFlClashSubnet.parseRoutes(dump.dropLast()))

        // When enterprise VPN summary routes cover all RFC 1918 pools, fallback still avoids
        // local NIC subnets and specific (/17../32) routes without blocking VM boot.
        let interfaces: [UTMFlClashSubnet.Block] = [0xc0a87f00...0xc0a87fff]
        let vpnSummaryRoutes: [UTMFlClashSubnet.Block] = [
            0xc0a80000...0xc0a8ffff,
            0xac100000...0xac1fffff,
            0x0a000000...0x0affffff,
            0xc0a88000...0xc0a880ff
        ]
        let fallback = try UTMFlClashSubnet.select(nil, interfaces: interfaces, routes: vpnSummaryRoutes)
        XCTAssertEqual(fallback.cidr, "192.168.129.0/30")
        XCTAssertThrowsError(try UTMFlClashSubnet.select("192.168.127.0/30", interfaces: interfaces, routes: vpnSummaryRoutes))
        XCTAssertEqual(try UTMFlClashSubnet.select("172.22.8.4/30", interfaces: interfaces, routes: vpnSummaryRoutes).cidr, "172.22.8.4/30")
    }

    func testCustomFlClashSubnetRoundTripOnBothBackends() throws {
        let encoder = PropertyListEncoder()
        let decoder = PropertyListDecoder()
        let url = URL(fileURLWithPath: "/example.yaml")
        var apple = adapter(url)
        let old = try decoder.decode(UTMAppleConfigurationNetwork.self, from: encoder.encode(apple))
        XCTAssertNil(old.flClashSettings.ipv4Subnet)
        apple.flClashSettings.ipv4Subnet = "192.168.126.0/30"
        let restored = try decoder.decode(UTMAppleConfigurationNetwork.self, from: encoder.encode(apple))
        XCTAssertEqual(restored.flClashSettings.ipv4Subnet, "192.168.126.0/30")
        XCTAssertNil(restored.flClashProfileURL)
        var qemu = UTMQemuConfigurationNetwork()
        qemu.mode = .flClash
        qemu.flClashSettings = apple.flClashSettings
        let card = try decoder.decode(UTMQemuConfigurationNetwork.self, from: encoder.encode(qemu))
        XCTAssertEqual(card.flClashSettings.ipv4Subnet, "192.168.126.0/30")
        XCTAssertNil(card.flClashSettings.flClashProfileURL)
        apple.flClashSettings.ipv4Subnet = "192.168.127.2/30"
        XCTAssertThrowsError(try UTMAppleConfigurationNetwork.flClashAdapter(in: [apple]))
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
        let updated = try await first?.select(group: "Region", node: "DIRECT")
        XCTAssertEqual(updated?.first?.current, "DIRECT")
        let other = try await second?.groups()
        XCTAssertEqual(other?.first?.current, "Tokyo")
        do {
            _ = try await first?.select(group: "Region", node: "invalid")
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

@MainActor
extension UTMFlClashTests {
    private var subscriptionProfile: String {
        """
        proxies:
          - {name: Tokyo, type: socks5, server: 127.0.0.1, port: 18081}
          - {name: Jakarta, type: socks5, server: 127.0.0.1, port: 18082}
        proxy-groups:
          - {name: Region, type: select, proxies: [Tokyo, Jakarta]}
        rules:
          - MATCH,Region
        """
    }

    func testLocalOnlyBlocksDownloadsAndCachesForJustOneVM() async throws {
        let id = UUID()
        let other = UUID()
        let subscription = UTMFlClashSubscription(name: "External", address: URL(string: "https://example.invalid/sub"),
                                                  intervalHours: 1, updated: .distantPast)
        var requests = 0
        let manager = UTMFlClashProfiles(vmID: id) { _ in
            requests += 1
            return Data(self.subscriptionProfile.utf8)
        }
        defer {
            UTMFlClashProfiles.resetLocalOnly(for: id)
            try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id))
        }
        XCTAssertTrue(manager.localOnly)
        XCTAssertTrue(UTMFlClashProfiles.localOnly(for: nil))
        let blocked = await manager.perform { try await manager.update(subscription) }
        XCTAssertFalse(blocked)
        XCTAssertEqual(manager.failure, .localOnly)
        XCTAssertEqual(requests, 0)
        try await manager.setLocalOnly(false)
        XCTAssertTrue(UTMFlClashProfiles(vmID: other).localOnly)
        XCTAssertFalse(UTMFlClashProfiles(vmID: id).localOnly)
        try await manager.update(subscription)
        XCTAssertEqual(requests, 1)
        let url = manager.file(subscription)
        let saved = try Data(contentsOf: url)
        try await manager.setLocalOnly(true)
        let batch = await manager.perform { try await manager.updateAll() }
        XCTAssertFalse(batch)
        XCTAssertEqual(requests, 1)
        XCTAssertThrowsError(try UTMFlClashNetwork.readProfile(url))
        do {
            _ = try await UTMFlClashNetwork.start(for: [adapter(url)], vmID: id)
            XCTFail("A cached subscription must not start")
        } catch let error as UTMFlClashError { XCTAssertEqual(error, .localOnly) }
        do {
            _ = try await UTMFlClashNetwork.preview(url, vmID: id)
            XCTFail("A cached subscription must not be offered for node selection")
        } catch let error as UTMFlClashError { XCTAssertEqual(error, .localOnly) }
        XCTAssertEqual(try Data(contentsOf: url), saved)
        XCTAssertThrowsError(try UTMFlClashNetwork.readProfile(XCTUnwrap(subscription.address)))
    }

    func testExternalListsCannotBeIntroducedByLocalFilesOrScripts() async throws {
        let id = UUID()
        let manager = UTMFlClashProfiles(vmID: id)
        let local = UTMFlClashSubscription(name: "Static", address: nil, intervalHours: 0, updated: Date())
        defer { try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id)) }
        let rules = Data(subscriptionProfile.utf8)
        try await manager.save(local, data: rules)
        let file = manager.file(local)
        let original = try Data(contentsOf: file)
        let invalid = Data("rules: [\"GEOSITE,gfw,REJECT\", \"MATCH,DIRECT\"]".utf8)
        let accepted = await manager.perform { try await manager.save(local, data: invalid) }
        XCTAssertFalse(accepted)
        XCTAssertEqual(manager.failure, .remoteResources)
        XCTAssertEqual(try Data(contentsOf: file), original)
        var settings = UTMFlClashOverrides()
        settings.script = "function main(c) { c.rules.unshift('GEOSITE,gfw,REJECT'); return c; }"
        let applied = await manager.perform { try await manager.saveOverrides(settings, source: file, reset: false) }
        XCTAssertFalse(applied)
        XCTAssertEqual(manager.failure, .remoteResources)
        XCTAssertEqual(try UTMFlClashOverrides.read(id), .init())
        let started = try await UTMFlClashNetwork.start(for: [adapter(file)], vmID: id)
        let live = try XCTUnwrap(started)
        do {
            try await live.reload(invalid, selections: [:])
            XCTFail("Geodata must be rejected before reload")
        } catch let error as UTMFlClashError { XCTAssertEqual(error, .remoteResources) }
        let groups = try await live.groups()
        XCTAssertEqual(groups.first?.current, "Tokyo")
    }

    func testSubscriptionStorageIsolationUpdateAndDelete() async throws {
        let id = UUID()
        let url = try XCTUnwrap(URL(string: "https://example.invalid/subscription?token=fixture"))
        let sub = UTMFlClashSubscription(name: "Test", address: url, intervalHours: 6, updated: .distantPast)
        let manager = UTMFlClashProfiles(vmID: id) { _ in Data(self.subscriptionProfile.utf8) }
        defer {
            UTMFlClashProfiles.resetLocalOnly(for: id)
            try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id))
        }
        try await manager.setLocalOnly(false)
        try await manager.update(sub)
        let file = manager.file(sub)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(UTMFlClashSubscription.identifier(file, for: id), sub.id)
        XCTAssertNil(UTMFlClashSubscription.identifier(file, for: UUID()))
        let loaded = try XCTUnwrap(UTMFlClashSubscription.list(for: id).first)
        XCTAssertFalse(loaded.isDue(at: loaded.updated.addingTimeInterval(3599)))
        XCTAssertTrue(loaded.isDue(at: loaded.updated.addingTimeInterval(6 * 3600)))
        var manual = loaded
        manual.name = "Renamed"
        manual.intervalHours = 0
        XCTAssertFalse(manual.isDue(at: .distantFuture))
        try await manager.update(manual)
        XCTAssertEqual(try UTMFlClashSubscription.list(for: id).map(\.name), ["Renamed"])
        let groups = try await UTMFlClashNetwork.preview(file, vmID: id)
        XCTAssertEqual(groups.first?.name, "Region")
        let previous = try Data(contentsOf: file)
        let bad = UTMFlClashProfiles(vmID: id) { _ in Data("rules: [".utf8) }
        let saved = await bad.perform { try await bad.update(sub) }
        XCTAssertFalse(saved)
        XCTAssertFalse(bad.error?.contains("token") ?? true)
        XCTAssertEqual(try Data(contentsOf: file), previous)
        XCTAssertThrowsError(try manager.remove(loaded, active: file))
        try manager.remove(loaded, active: nil)
        XCTAssertTrue(try UTMFlClashSubscription.list(for: id).isEmpty)
    }

    func testSubscriptionRegistryReloadAndNoURLInExport() async throws {
        try XCTSkipUnless(VZVirtualMachine.isSupported)
        let config = UTMAppleConfiguration()
        let id = config.information.uuid
        let manager = UTMFlClashProfiles(vmID: id) { _ in Data("c29ja3M1Oi8vMTI3LjAuMC4xOjEwODAjVG9reW8=".utf8) }
        let url = try XCTUnwrap(URL(string: "https://example.invalid/no-export-token"))
        let sub = UTMFlClashSubscription(name: "Test", address: url, intervalHours: 0, updated: Date())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        let package = root.appendingPathComponent("test.utm")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer {
            UTMFlClashProfiles.resetLocalOnly(for: id)
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id))
        }
        try await manager.setLocalOnly(false)
        try await manager.update(sub)
        config.information.name = "test"
        config.system.boot = try UTMAppleConfigurationBoot(for: .linux)
        config.networks = [adapter(manager.file(sub))]
        config.networks[0].flClashSelections = ["PROXY": "Tokyo"]
        let vm = try UTMAppleVirtualMachine(packageUrl: package, configuration: config)
        defer {
            UTMRegistry.shared.remove(entry: vm.registryEntry)
            UTMRegistry.shared.sync()
        }
        try await vm.save()
        try vm.reload(from: package)
        XCTAssertEqual(vm.currentFlClashProfile, manager.file(sub))
        let encoded = try PropertyListEncoder().encode(vm.registryEntry)
        let entry = try PropertyListDecoder().decode(UTMRegistryEntry.self, from: encoded)
        XCTAssertNil(entry.flClashProfile)
        XCTAssertEqual(entry.flClashSubscriptionID, sub.id)
        XCTAssertEqual(entry.flClashSelections["PROXY"], "Tokyo")
        let exported = try Data(contentsOf: package.appendingPathComponent("config.plist"))
        for data in [encoded, exported] {
            XCTAssertNil(data.range(of: Data("no-export-token".utf8)))
        }
        let instance = try await UTMFlClashNetwork.start(for: vm.config.networks, vmID: id)
        let groups = try await instance?.groups()
        XCTAssertEqual(groups?.first?.current, "Tokyo")
    }

    func testReloadPreservesLastGoodProfileAndShowsGuestConnectionsOnly() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(subscriptionProfile.utf8).write(to: url)
        let started = try await UTMFlClashNetwork.start(for: [adapter(url)])
        let network = try XCTUnwrap(started)
        let picks = ["Region": "Jakarta"]
        try await network.reload(Data(subscriptionProfile.utf8), selections: picks)
        for invalid in ["rules: [", "rules:\n  - MATCH,DIRECT", "rules:\n  - MATCH,missing"] {
            do {
                try await network.reload(Data(invalid.utf8), selections: picks)
                XCTFail("An invalid or stale profile was installed")
            } catch {}
            let groups = try await network.groups()
            XCTAssertEqual(groups.first?.current, "Jakarta")
        }
        let snapshot = try await network.connections()
        XCTAssertTrue(snapshot.rows.isEmpty)
        let count = try await network.disconnect(nil)
        XCTAssertEqual(count, 0)
        do {
            _ = try await network.disconnect(0)
            XCTFail("A single connection cannot use the all-flows identifier")
        } catch {}
    }

    func testInvalidSubscriptionURLsAreNotFetched() throws {
        for text in ["file:///tmp/config", "ftp://example.invalid/file", "https://user:password@example.invalid/x"] {
            XCTAssertFalse(UTMFlClashSubscription.validAddress(try XCTUnwrap(URL(string: text))))
        }
    }
}

@MainActor
extension UTMFlClashTests {
    func testOverridesStayWithTheVMAndSurviveSourceUpdates() async throws {
        let id = UUID()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString + ".yaml")
        let manager = UTMFlClashProfiles(vmID: id)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id))
        }
        let rule = try UTMFlClashOverrides.rule(kind: "IP-CIDR", value: "192.0.2.42", target: "DIRECT", noResolve: true)
        XCTAssertEqual(rule, "IP-CIDR,192.0.2.42/32,DIRECT,no-resolve")
        XCTAssertThrowsError(try UTMFlClashOverrides.rule(kind: "DOMAIN", value: "bad,example", target: "DIRECT", noResolve: false))
        var edits = UTMFlClashOverrides()
        edits.rules = [rule]
        edits.groups = "proxy-groups:\n  - {name: Custom, type: select, proxies: [Region, REJECT]}"
        try Data(subscriptionProfile.utf8).write(to: file)
        try await manager.saveOverrides(edits, source: file, reset: false)
        XCTAssertEqual(try UTMFlClashOverrides.read(id), edits)
        XCTAssertEqual(try UTMFlClashOverrides.read(UUID()), UTMFlClashOverrides())
        let attrs = try FileManager.default.attributesOfItem(atPath: UTMFlClashOverrides.file(id).path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        let refreshed = subscriptionProfile.replacingOccurrences(of: "Jakarta", with: "London")
        try Data(refreshed.utf8).write(to: file)
        let groups = try await UTMFlClashNetwork.preview(file, vmID: id)
        XCTAssertEqual(groups.map(\.name), ["Custom", "Region"])
        XCTAssertEqual(groups.last?.nodes.last?.name, "London")
        let base = try await UTMFlClashNetwork.preview(file, vmID: UUID())
        XCTAssertEqual(base.map(\.name), ["Region"])
        var invalid = edits
        invalid.rules = ["DOMAIN,example.net,Broken"]
        let applied = await manager.perform { try await manager.saveOverrides(invalid, source: file, reset: false) }
        XCTAssertFalse(applied)
        XCTAssertEqual(try UTMFlClashOverrides.read(id), edits)
        XCTAssertEqual(try Data(contentsOf: file), Data(refreshed.utf8))
        let session = try await UTMFlClashNetwork.start(for: [adapter(file)], vmID: id)
        let live = try XCTUnwrap(session)
        let rules: [UTMFlClashEvent] = try await live.inspect("rules")
        XCTAssertTrue(rules.first?.label.contains("192.0.2.42") == true)
        let route: String = try await live.inspect("route", name: "192.0.2.42", kind: "443")
        XCTAssertTrue(route.contains("DIRECT"), route)
        let otherRoute: String = try await live.inspect("route", name: "192.0.2.41", kind: "443")
        XCTAssertTrue(otherRoute.contains("Region"), otherRoute)
        let stats: UTMFlClashStats = try await live.inspect("stats")
        XCTAssertEqual(stats.active, 0)
        let reset: Bool = try await live.inspect("reset")
        XCTAssertTrue(reset)
        try Data("broken".utf8).write(to: UTMFlClashOverrides.file(id))
        XCTAssertThrowsError(try UTMFlClashOverrides.read(id))
        do {
            _ = try await UTMFlClashNetwork.start(for: [adapter(file)], vmID: id)
            XCTFail("Corrupt overrides must block startup")
        } catch let error as UTMFlClashError {
            XCTAssertEqual(error, .invalidOverrides)
        }
    }

    func testDNSDiagnosticsUseTheCurrentEngine() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("hosts:\n  vm.test: 192.0.2.30\ndns:\n  enable: true\nrules:\n  - MATCH,REJECT".utf8).write(to: url)
        let session = try await UTMFlClashNetwork.start(for: [adapter(url)])
        let live = try XCTUnwrap(session)
        let result: String = try await live.inspect("lookup", name: "vm.test", kind: "A")
        XCTAssertTrue(result.contains("192.0.2.30"))
        let flushed: Bool = try await live.inspect("flush")
        XCTAssertTrue(flushed)
        let providers: [UTMFlClashEvent] = try await live.inspect("providers")
        XCTAssertTrue(providers.isEmpty)
        do {
            let _: Bool = try await live.inspect("update", name: "missing")
            XCTFail("Unknown provider")
        } catch let error as UTMFlClashError {
            XCTAssertEqual(error, .diagnostics)
        }
    }
}

@MainActor
extension UTMFlClashTests {
    func testEncryptedBackupRoundTripAndTampering() async throws {
        typealias Profile = UTMFlClashSubscription
        let id = UUID()
        let other = UUID()
        defer {
            for vm in [id, other] {
                UTMFlClashProfiles.resetLocalOnly(for: vm)
                try? FileManager.default.removeItem(at: Profile.directory(vm))
            }
        }
        let manager = UTMFlClashProfiles(vmID: id)
        let address = try XCTUnwrap(URL(string: "https://example.invalid/private-subscription"))
        let item = Profile(name: "One", address: address, intervalHours: 24, updated: Date())
        let local = Profile(name: "Two", address: nil, intervalHours: 0, updated: Date())
        try await manager.setLocalOnly(false)
        try await manager.save(item, data: Data(subscriptionProfile.utf8))
        try await manager.save(local, data: Data("rules:\n  - MATCH,REJECT".utf8))
        var edits = UTMFlClashOverrides()
        edits.rules = ["DOMAIN,private.test,REJECT"]
        try await manager.saveOverrides(edits, source: manager.file(item), reset: false)
        let backup = try UTMFlClashBackup.snapshot(vmID: id, url: manager.file(item), picks: ["Region": "Tokyo"])
        let bytes = try backup.seal(password: "test passphrase")
        XCTAssertNil(bytes.range(of: Data("private-subscription".utf8)))
        XCTAssertNil(bytes.range(of: Data("private.test".utf8)))
        XCTAssertThrowsError(try UTMFlClashBackup.open(bytes, password: "wrong"))
        var modified = bytes
        modified[bytes.count - 1] ^= 1
        XCTAssertThrowsError(try UTMFlClashBackup.open(modified, password: "test passphrase"))
        let decoded = try UTMFlClashBackup.open(bytes, password: "test passphrase")
        let target = UTMFlClashProfiles(vmID: other)
        let blocked = await target.perform { _ = try await target.restore(decoded) }
        XCTAssertFalse(blocked)
        XCTAssertEqual(target.failure, .localOnly)
        XCTAssertTrue(try Profile.list(for: other).isEmpty)
        try await target.setLocalOnly(false)
        let active = try await target.restore(decoded)
        XCTAssertEqual(decoded.selections["Region"], "Tokyo")
        XCTAssertNotEqual(Profile.identifier(active, for: other), item.id)
        XCTAssertEqual(try Profile.read(XCTUnwrap(active)).subscription.address, address)
        XCTAssertEqual(try UTMFlClashOverrides.read(other), edits)
        XCTAssertEqual(try Profile.list(for: other).map(\.name), ["One", "Two"])
        XCTAssertEqual(try Profile.list(for: id).count, 2)
        XCTAssertThrowsError(try UTMFlClashWebDAV.request(url: XCTUnwrap(URL(string: "http://example.invalid/file")), user: "", password: "", upload: bytes))
        let put = try UTMFlClashWebDAV.request(url: address, user: "user", password: "test", upload: bytes)
        XCTAssertEqual(put.httpMethod, "PUT")
        XCTAssertEqual(put.httpBody, bytes)
        XCTAssertEqual(try UTMFlClashWebDAV.request(url: address, user: "", password: "", upload: nil).httpMethod, "GET")
    }

    func testSubscriptionUsageAndBatchUpdatePartialFailure() async throws {
        typealias Profile = UTMFlClashSubscription
        let usage = try XCTUnwrap(Profile.Usage("upload=40; Download=60; total=300; expire=2000000000"))
        XCTAssertEqual(usage.used, 100)
        XCTAssertEqual(usage.total, 300)
        XCTAssertEqual(usage.expires?.timeIntervalSince1970, 2000000000)
        XCTAssertNil(Profile.Usage("not-a-quota"))
        XCTAssertNil(Profile.Usage("upload=9223372036854775807; download=1"))
        let id = UUID()
        defer {
            UTMFlClashProfiles.resetLocalOnly(for: id)
            try? FileManager.default.removeItem(at: Profile.directory(id))
        }
        let manager = UTMFlClashProfiles(vmID: id) { url in
            if url.lastPathComponent == "broken" { throw UTMFlClashError.download }
            return Data("rules:\n  - MATCH,REJECT".utf8)
        }
        let original = Data(subscriptionProfile.utf8)
        try await manager.setLocalOnly(false)
        for name in ["broken", "local", "working"] {
            let item = Profile(name: name, address: name == "local" ? nil : URL(string: "https://example.invalid/" + name), intervalHours: 0, updated: Date())
            try await manager.save(item, data: original)
        }
        let success = await manager.perform { try await manager.updateAll() }
        XCTAssertFalse(success)
        XCTAssertEqual(manager.failure, .download)
        for item in manager.items {
            let content = try Profile.read(manager.file(item)).content
            XCTAssertEqual(content == original, item.name != "working")
        }
    }
}

@MainActor
extension UTMFlClashTests {
    func testQemuUsesPrivateDatagramOnlyAndRejectsAdditionalDevices() throws {
        let config = UTMQemuConfiguration.testFixture(named: "VM")
        var card = UTMQemuConfigurationNetwork()
        card.mode = .flClash
        card.hardware = QEMUNetworkDevice_aarch64.virtio_net_pci
        card.vlanGuestAddress = "192.168.0.0/24"
        card.isIsolateFromHost = true
        config.networks = [card]
        XCTAssertThrowsError(try config.validateFlClash())
        card.flClashSettings.setFlClashProfile(URL(fileURLWithPath: "/private/test.yaml"))
        config.networks = [card]
        XCTAssertNoThrow(try config.validateFlClash())
        XCTAssertFalse(card.isVmnet)
        let encoded = try PropertyListEncoder().encode(card)
        XCTAssertNil(encoded.range(of: Data("test.yaml".utf8)))
        let arguments = config.allArguments.map(\.string)
        let marker = try XCTUnwrap(arguments.firstIndex(of: "-netdev"))
        XCTAssertEqual(arguments[marker + 1], "dgram,id=net0,local.type=fd,local.str=0")
        XCTAssertFalse(arguments.contains(where: { $0.contains("vmnet-") || $0.contains("usb-redir") || $0.contains("hostfwd") }))
        config.networks.append(.init())
        XCTAssertThrowsError(try config.validateFlClash())
        config.networks = [card]
        for bad in ["-nic user", "-readconfig file", "-append linux -netdev user,id=x", "-device usb-host"] {
            config.qemu.additionalArguments = [QEMUArgument(bad)]
            XCTAssertThrowsError(try config.validateFlClash())
        }
        config.qemu.additionalArguments = [QEMUArgument("-append \"console=ttyAMA0 rdinit=/init\"")]
        XCTAssertNoThrow(try config.validateFlClash())
        for mode: QEMUSerialMode in [.tcpClient, .tcpServer] {
            var serial = UTMQemuConfigurationSerial()
            serial.mode = mode
            serial.tcpHostAddress = "192.0.2.1"
            config.serials = [serial]
            XCTAssertThrowsError(try config.validateFlClash()) { error in
                XCTAssertEqual(error as? UTMFlClashError, .tcpSerial)
            }
        }
        var builtinSerial = UTMQemuConfigurationSerial()
        builtinSerial.mode = .builtin
        config.serials = [builtinSerial]
        XCTAssertNoThrow(try config.validateFlClash())
    }
}

private final class FlClashFixtureTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let code: Int
        let bytes: Data
        switch (url.path, request.httpMethod) {
        case ("/profiles", "GET"):
            code = 200
            bytes = Data("rules:\n  - MATCH,REJECT".utf8)
        case ("/archive", "PUT"), ("/archive", "GET"):
            code = request.value(forHTTPHeaderField: "Authorization") == nil ? 401 : 200
            bytes = Data([0, 1, 0, 2])
        default:
            code = 404
            bytes = Data()
        }
        let headers = ["Subscription-Userinfo": "upload=100; download=300; total=500"]
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension UTMFlClashTests {
    func testWebDAVAndSubscriptionUseAnIsolatedTransport() async throws {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [FlClashFixtureTransport.self]
        let endpoint = try XCTUnwrap(URL(string: "https://example.invalid/archive"))
        let web = UTMFlClashWebDAV()
        let upload = try await web.transfer(url: endpoint, user: "fixture", password: "test", upload: Data([0,1,0,2]), configuration: session)
        XCTAssertTrue(upload.isEmpty)
        let download = try await web.transfer(url: endpoint, user: "fixture", password: "test", upload: nil, configuration: session)
        XCTAssertEqual(download, Data([0,1,0,2]))
        do {
            _ = try await web.transfer(url: endpoint, user: "", password: "", upload: nil, configuration: session)
            XCTFail("Rejected authentication")
        } catch let error as UTMFlClashError {
            XCTAssertEqual(error, .webDAV)
        }
        let url = endpoint.deletingLastPathComponent().appendingPathComponent("profiles")
        let result = try await UTMFlClashSubscription.download(url, configuration: session)
        XCTAssertEqual(result.usage?.used, 400)
        XCTAssertEqual(result.usage?.total, 500)
        XCTAssertEqual(result.content, Data("rules:\n  - MATCH,REJECT".utf8))
    }
}

@MainActor
extension UTMFlClashTests {
    func testPrivacyDefaultsAndOldOverrides() throws {
        let legacy: [String: Any] = ["mode": "rule", "target": "", "rules": [String](),
                                     "nodes": "", "groups": "", "settings": "", "script": "", "dns": ""]
        let bytes = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        let old = try PropertyListDecoder().decode(UTMFlClashOverrides.self, from: bytes)
        XCTAssertTrue(old.privacy.dns)
        XCTAssertTrue(old.privacy.webRTC)
        XCTAssertTrue(try UTMFlClashOverrides.read(UUID()).privacy.dns)
        XCTAssertTrue(try UTMFlClashOverrides.read(UUID()).privacy.webRTC)
        var edited = old
        edited.privacy.webRTC = false
        XCTAssertTrue(edited.privacy.dns)
        let saved = try PropertyListEncoder().encode(edited)
        XCTAssertEqual(try PropertyListDecoder().decode(UTMFlClashOverrides.self, from: saved), edited)
        edited.privacy.webRTC = true
        XCTAssertEqual(edited, old)
    }

    func testPrivacyIsPerVMAndCannotBeDisabledByScriptOrProfile() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        let config = Data("dns:\n  enable: false\nrules:\n  - MATCH,DIRECT".utf8)
        try config.write(to: source)
        let a = UUID(), b = UUID()
        defer {
            try? FileManager.default.removeItem(at: source)
            for id in [a, b] { try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id)) }
        }
        let manager = UTMFlClashProfiles(vmID: a)
        var custom = UTMFlClashOverrides()
        custom.privacy.webRTC = false
        custom.script = "function main(c) { c.protection = {dns:false, webRTC:false}; c.dns = {enable:false}; return c; }"
        try await manager.saveOverrides(custom, source: source, reset: false)
        XCTAssertEqual(try UTMFlClashOverrides.read(a).privacy, custom.privacy)
        XCTAssertEqual(try UTMFlClashOverrides.read(b).privacy, .init())
        let first = try await UTMFlClashNetwork.start(for: [adapter(source)], vmID: a)
        let second = try await UTMFlClashNetwork.start(for: [adapter(source)], vmID: b)
        let firstVM = try XCTUnwrap(first)
        let secondVM = try XCTUnwrap(second)
        func check(_ instance: UTMFlClashNetwork, port: Int, blocked: Bool) async {
            do {
                let result: String = try await instance.inspect("route", name: "192.0.2.45", kind: String(port))
                XCTAssertFalse(blocked, result)
                XCTAssertTrue(result.contains("DIRECT"))
            } catch let error as UTMFlClashError {
                XCTAssertTrue(blocked)
                XCTAssertEqual(error, .diagnostics)
            } catch { XCTFail("Unexpected error \(error)") }
        }
        await check(firstVM, port: 3478, blocked: false)
        await check(firstVM, port: 853, blocked: true)
        await check(secondVM, port: 3478, blocked: true)
        await check(secondVM, port: 853, blocked: true)
        await check(secondVM, port: 80, blocked: false)
        custom.privacy.webRTC = true
        custom.privacy.dns = false
        try await firstVM.reload(custom.applying(to: config), selections: [:], privacy: custom.privacy)
        await check(firstVM, port: 3478, blocked: true)
        await check(firstVM, port: 853, blocked: false)
        await check(secondVM, port: 853, blocked: true)
        try await firstVM.reload(custom.applying(to: config), selections: [:])
        await check(firstVM, port: 853, blocked: true)
        XCTAssertEqual(try Data(contentsOf: source), config)
    }

    func testYAMLMatchTakesPriorityOverTheDefaultDNSProxy() async throws {
        let id = UUID()
        let manager = UTMFlClashProfiles(vmID: id)
        defer { try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id)) }
        let item = UTMFlClashSubscription(name: "Local", address: nil, intervalHours: 0, updated: Date())
        let data = Data(subscriptionProfile.utf8)
        let noProxyMatch = Data(subscriptionProfile.replacingOccurrences(of: "MATCH,Region", with: "MATCH,DIRECT").utf8)
        try await manager.save(item, data: noProxyMatch)
        let url = manager.file(item)
        var edits = UTMFlClashOverrides()
        edits.privacy.proxy = "Tokyo"
        edits.privacy.webRTC = false
        try await manager.saveOverrides(edits, source: url, reset: false)
        let automatic = try edits.compose(data)
        XCTAssertTrue(automatic.dnsFollowsMatch)
        XCTAssertEqual(automatic.dnsTarget, "Region")
        let fallback = try edits.compose(noProxyMatch)
        XCTAssertFalse(fallback.dnsFollowsMatch)
        XCTAssertEqual(fallback.dnsTarget, "Tokyo")
        let snapshot = try UTMFlClashBackup.snapshot(vmID: id, url: url, picks: [:])
        let decoded = try UTMFlClashBackup.open(snapshot.seal(password: "fixture"), password: "fixture")
        XCTAssertEqual(decoded.overrides.privacy, edits.privacy)
        edits.privacy.proxy = "Missing"
        XCTAssertThrowsError(try edits.compose(noProxyMatch))
        let success = await manager.perform { try await manager.saveOverrides(edits, source: url, reset: false) }
        XCTAssertFalse(success)
        XCTAssertEqual(try UTMFlClashOverrides.read(id).privacy.proxy, "Tokyo")
        edits.privacy.dns = false
        XCTAssertNil(try edits.compose(noProxyMatch).dnsTarget)
        XCTAssertEqual(try edits.compose(data).dnsTarget, "Region")
    }

    func testOldDomainExceptionsAreDroppedFromOverridesAndRestoredBackups() async throws {
        typealias Profile = UTMFlClashSubscription
        let a = UUID(), b = UUID()
        defer {
            for id in [a, b] { try? FileManager.default.removeItem(at: Profile.directory(id)) }
        }
        let manager = UTMFlClashProfiles(vmID: a)
        let item = Profile(name: "Local", address: nil, intervalHours: 0, updated: Date())
        let data = Data(subscriptionProfile.utf8)
        try await manager.save(item, data: data)
        let url = manager.file(item)
        var edits = UTMFlClashOverrides()
        edits.privacy.webRTC = false
        edits.privacy.proxy = "Tokyo"
        edits.rules = ["DOMAIN,local.test,DIRECT"]
        let plist = try PropertyListEncoder().encode(edits)
        var legacy = try XCTUnwrap(PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        var protection = try XCTUnwrap(legacy["protection"] as? [String: Any])
        protection["hostDomains"] = "corp.test\n=localhost"
        legacy["protection"] = protection
        let old = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        try old.write(to: UTMFlClashOverrides.file(a))
        let loaded = try UTMFlClashOverrides.read(a)
        XCTAssertEqual(loaded, edits)
        XCTAssertFalse(try loaded.privacy.encoded().contains("hostDomains"))
        let backup = try UTMFlClashBackup.snapshot(vmID: a, url: url, picks: [:])
        let encoded = try PropertyListEncoder().encode(backup)
        var previous = try XCTUnwrap(PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        previous["overrides"] = legacy
        let oldBackup = try PropertyListSerialization.data(fromPropertyList: previous, format: .binary, options: 0)
        let decoded = try PropertyListDecoder().decode(UTMFlClashBackup.self, from: oldBackup)
        let destination = UTMFlClashProfiles(vmID: b)
        let active = try await destination.restore(decoded)
        XCTAssertNotNil(active)
        XCTAssertEqual(try UTMFlClashOverrides.read(b), edits)
        let restored = try Data(contentsOf: UTMFlClashOverrides.file(b))
        XCTAssertNil(restored.range(of: Data("hostDomains".utf8)))
        XCTAssertNil(restored.range(of: Data("corp.test".utf8)))
        XCTAssertEqual(try UTMFlClashNetwork.readProfile(url), data)
    }

    func testOldPrivacyDocumentPreservesUnrelatedSettings() throws {
        let data = Data(#"{"dns":false,"webRTC":true,"proxy":"Region","hostDomains":"*"}"#.utf8)
        let old = try JSONDecoder().decode(UTMFlClashProtection.self, from: data)
        XCTAssertFalse(old.dns)
        XCTAssertTrue(old.webRTC)
        XCTAssertEqual(old.proxy, "Region")
        XCTAssertFalse(try old.encoded().contains("hostDomains"))
    }

    func testLocalDirectUsesMacDNSWhileASubscriptionRequiresAnExplicitOverride() async throws {
        let id = UUID()
        let manager = UTMFlClashProfiles(vmID: id)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer {
            UTMFlClashProfiles.resetLocalOnly(for: id)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id))
        }
        let yaml = Data("""
        hosts:
          localhost: 192.0.2.40
        rules:
          - DOMAIN,localhost,DIRECT
          - MATCH,REJECT
        """.utf8)
        try yaml.write(to: url)
        let source = UTMFlClashSubscription(name: "Test", address: URL(string: "https://example.invalid/test"),
                                             intervalHours: 0, updated: Date())
        try await manager.setLocalOnly(false)
        try await manager.save(source, data: yaml)
        let subscription = manager.file(source)
        let local = try await UTMFlClashNetwork.start(for: [adapter(url)], vmID: UUID())
        let remote = try await UTMFlClashNetwork.start(for: [adapter(subscription)], vmID: id)
        let localNetwork = try XCTUnwrap(local)
        let network = try XCTUnwrap(remote)
        let direct: String = try await localNetwork.inspect("lookup", name: "localhost", kind: "A")
        XCTAssertTrue(direct.contains("127.0.0.1"), direct)
        let protected: String = try await network.inspect("lookup", name: "localhost", kind: "A")
        XCTAssertTrue(protected.contains("192.0.2.40"), protected)
        var edits = UTMFlClashOverrides()
        edits.rules = ["DOMAIN,localhost,DIRECT"]
        let origin = try edits.source(for: subscription, vmID: id)
        XCTAssertEqual(origin.trustedRules, 1)
        try await network.reload(edits.applying(to: yaml), selections: [:], source: origin)
        let approved: String = try await network.inspect("lookup", name: "localhost", kind: "A")
        XCTAssertTrue(approved.contains("127.0.0.1"), approved)
        try await network.reload(yaml, selections: [:], source: UTMFlClashSource(trustedRules: 0, allowRemote: true, subscription: true))
        let removed: String = try await network.inspect("lookup", name: "localhost", kind: "A")
        XCTAssertTrue(removed.contains("192.0.2.40"), removed)
        XCTAssertEqual(try Data(contentsOf: url), yaml)
    }

    func testOnlyCurrentDirectRuleCanSelectMacDNSOnReload() async throws {
        let id = UUID()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: UTMFlClashSubscription.directory(id))
        }
        let yaml = "hosts:\n  localhost: 192.0.2.40\n" + subscriptionProfile
        let original = Data(yaml.utf8)
        try original.write(to: url)
        let old = Data(#"{"dns":true,"webRTC":true,"proxy":"","hostDomains":"=localhost"}"#.utf8)
        var edits = UTMFlClashOverrides()
        edits.privacy = try JSONDecoder().decode(UTMFlClashProtection.self, from: old)
        let manager = UTMFlClashProfiles(vmID: id)
        try await manager.saveOverrides(edits, source: url, reset: false)
        let instance = try await UTMFlClashNetwork.start(for: [adapter(url)], vmID: id)
        let vm = try XCTUnwrap(instance)
        func lookup() async throws -> String {
            try await vm.inspect("lookup", name: "localhost", kind: "A")
        }
        let initial = try await lookup()
        XCTAssertTrue(initial.contains("192.0.2.40"), initial)
        for (action, expected) in [("DIRECT", "127.0.0.1"), ("Region", "192.0.2.40")] {
            edits.rules = ["DOMAIN,localhost,\(action)"]
            try await vm.reload(edits.applying(to: original), selections: [:], source: edits.source(for: url, vmID: id))
            let answer = try await lookup()
            XCTAssertTrue(answer.contains(expected), answer)
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }
}
