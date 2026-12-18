// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

struct UTMFlClashSettings: Sendable {
    var flClashProfileURL: URL?
    var flClashSelections: [String: String] = [:]
    var ipv4Subnet: String?

    mutating func setFlClashProfile(_ url: URL) {
        if flClashProfileURL != url { flClashSelections.removeAll() }
        flClashProfileURL = url
    }
}

protocol UTMFlClashMachine: UTMVirtualMachine {
    @MainActor var flClashSettings: UTMFlClashSettings? { get set }
    @MainActor var isChangingFlClash: Bool { get set }
    @MainActor var profileManager: UTMFlClashProfiles? { get set }
    @MainActor func activeFlClashNetwork() async throws -> UTMFlClashNetwork
}

@MainActor
extension UTMFlClashMachine {
    var flClashProfiles: UTMFlClashProfiles {
        if let manager = profileManager, manager.vmID == config.information.uuid { return manager }
        profileManager?.stopMonitoring()
        let manager = UTMFlClashProfiles(vmID: config.information.uuid, vm: self)
        profileManager = manager
        return manager
    }

    var currentFlClashProfile: URL? {
        flClashSettings?.flClashProfileURL
    }

    func inspectFlClash<T: Decodable & Sendable>(_ action: String, name: String = "", kind: String = "") async throws -> T {
        try await activeFlClashNetwork().inspect(action, name: name, kind: kind)
    }

    func flClashConnections() async throws -> UTMFlClashConnections {
        try await activeFlClashNetwork().connections()
    }

    func disconnectFlClash(_ id: UInt64?) async throws {
        _ = try await activeFlClashNetwork().disconnect(id)
    }

    func applyFlClashProfile(_ url: URL, data: Data, reset: Bool = false, staged: URL? = nil,
                             overrides: UTMFlClashOverrides? = nil, restoredPicks: [String: String]? = nil,
                             isSubscription: Bool? = nil, localOnly: Bool? = nil) async throws {
        guard !isChangingFlClash else { throw UTMFlClashError.busy }
        isChangingFlClash = true
        defer { isChangingFlClash = false }
        let network = try await activeFlClashNetwork()
        guard let old = flClashSettings else {
            throw UTMFlClashError.unavailable
        }
        let picks = restoredPicks ?? (old.flClashProfileURL == url && !reset ? old.flClashSelections : [:])
        let subscriptionID = UTMFlClashSubscription.identifier(url, for: config.information.uuid)
        guard subscriptionID != nil || !UTMFlClashSubscription.isManaged(url) else { throw UTMFlClashError.missingProfile }
        let local = subscriptionID == nil ? try UTMRegistryEntry.File(url: url, isReadOnly: true) : nil
        try Task.checkCancellation()
        let vmID = config.information.uuid
        let (candidate, policy, origin) = try await UTMFlClashNetwork.background {
            let edits = try overrides ?? UTMFlClashOverrides.read(vmID)
            let source = try edits.source(for: url, vmID: vmID, isSubscription: isSubscription, localOnly: localOnly)
            return (try edits.applying(to: data), edits.privacy, source)
        }
        try Task.checkCancellation()
        try await network.reload(candidate, selections: picks, privacy: policy, source: origin)
        if let staged = staged {
            do {
                try UTMFlClashSubscription.publish(staged, to: overrides == nil ? url : UTMFlClashOverrides.file(vmID))
            } catch {
                let (previous, oldPolicy, oldOrigin) = try await UTMFlClashNetwork.background {
                    guard let previous = old.flClashProfileURL else { throw UTMFlClashError.unavailable }
                    let edits = try UTMFlClashOverrides.read(vmID)
                    let source = try edits.source(for: previous, vmID: vmID)
                    let data = try UTMFlClashNetwork.readProfile(previous, allowRemote: source.allowRemote)
                    return (try edits.applying(to: data), edits.privacy, source)
                }
                try await network.reload(previous, selections: old.flClashSelections, privacy: oldPolicy, source: oldOrigin)
                throw UTMFlClashError.storage
            }
        }
        guard try await activeFlClashNetwork() === network, flClashSettings != nil else {
            throw UTMFlClashError.unavailable
        }
        flClashSettings = UTMFlClashSettings(flClashProfileURL: local?.url ?? url, flClashSelections: picks,
                                             ipv4Subnet: old.ipv4Subnet)
        registryEntry.flClashSubscriptionID = subscriptionID
        registryEntry.flClashProfile = local
        registryEntry.flClashSelections = picks
    }

    func flClashGroups() async throws -> [UTMFlClashGroup] {
        try await activeFlClashNetwork().groups()
    }

    func flClashDelay(group: String, node: String) async throws -> Int {
        try await activeFlClashNetwork().delay(group: group, node: node)
    }

    func selectFlClashNode(group: String, node: String) async throws -> [UTMFlClashGroup] {
        guard !isChangingFlClash else { throw UTMFlClashError.busy }
        isChangingFlClash = true
        defer { isChangingFlClash = false }
        let network = try await activeFlClashNetwork()
        let groups = try await network.select(group: group, node: node)
        // A stopped session must never overwrite a new VM session's selection.
        guard try await activeFlClashNetwork() === network,
              flClashSettings != nil,
              let result = groups.first(where: { $0.name == group }) else {
            throw UTMFlClashError.unavailable
        }
        let accepted = result.isAutomatic ? result.fixed : result.current
        guard node.isEmpty || accepted == node else { throw UTMFlClashError.rejectedSelection }
        let saved = node.isEmpty ? nil : node
        flClashSettings?.flClashSelections[group] = saved
        registryEntry.flClashSelections[group] = saved
        return groups
    }
}

extension UTMQemuVirtualMachine: UTMFlClashMachine {
    @MainActor var flClashSettings: UTMFlClashSettings? {
        get { config.networks.first(where: { $0.mode == .flClash })?.flClashSettings }
        set {
            if let index = config.networks.firstIndex(where: { $0.mode == .flClash }), let value = newValue {
                config.networks[index].flClashSettings = value
            }
        }
    }

    @MainActor func activeFlClashNetwork() async throws -> UTMFlClashNetwork {
        guard state == .started, let network = flClashNetwork else { throw UTMFlClashError.unavailable }
        return network
    }

    @MainActor func prepareFlClash() async throws -> FileHandle? {
        try config.validateFlClash()
        guard let adapter = config.networks.first(where: { $0.mode == .flClash }) else { return nil }
        let network = try await UTMFlClashNetwork.start(settings: adapter.flClashSettings, macAddress: adapter.macAddress,
                                                       vmID: config.information.uuid)
        try Task.checkCancellation()
        flClashNetwork = network
        flClashProfiles.prepareSession(network)
        return network.fileHandle
    }
}

@MainActor extension UTMQemuConfiguration {
    var usesFlClash: Bool { networks.contains(where: \.usesFlClash) }

    func validateFlClash() throws {
        guard usesFlClash else { return }
        guard networks.count == 1 else { throw UTMFlClashError.extraNetwork }
        guard !serials.contains(where: { $0.mode == .tcpClient || $0.mode == .tcpServer }) else { throw UTMFlClashError.tcpSerial }
        guard networks[0].flClashSettings.flClashProfileURL != nil else { throw UTMFlClashError.missingProfile }
        if let subnet = networks[0].flClashSettings.ipv4Subnet {
            _ = try UTMFlClashSubnet.parse(subnet)
        }
        guard allowsFlClashArguments else { throw UTMFlClashError.customArguments }
    }
}

#if WITH_SERVER
extension UTMFlClashMachine {
    @MainActor
    func flClashControl(_ action: UTMRemoteMessageServer.FlClashControl.Action) async throws -> UTMRemoteMessageServer.FlClashControl.Reply {
        typealias Control = UTMRemoteMessageServer.FlClashControl
        switch action {
        case .groups:
            return .init(groups: try await flClashGroups())
        case let .select(group, node, _):
            guard !group.contains("\0"), !node.contains("\0"),
                  let visible = try await flClashGroups().first(where: { $0.name == group }),
                  visible.canSelect, (node.isEmpty && visible.isAutomatic) || visible.nodes.contains(where: { $0.name == node }) else {
                throw UTMFlClashError.rejectedSelection
            }
            return .init(groups: try await selectFlClashNode(group: group, node: node))
        case let .delay(group, node):
            guard !group.contains("\0"), !node.contains("\0") else { throw UTMFlClashError.rejectedSelection }
            return .init(delay: try await flClashDelay(group: group, node: node))
        case .connections:
            return .init(connections: try await flClashConnections())
        case let .disconnect(id):
            try await disconnectFlClash(id)
            return .init(connections: try await flClashConnections())
        case .profiles, .use, .reload, .update:
            let manager = flClashProfiles
            await manager.load()
            let success = await manager.perform {
                switch action {
                case .use(let id), .update(let id):
                    guard let item = manager.items.first(where: { $0.id == id }) else { throw UTMFlClashError.missingProfile }
                    guard !manager.localOnly || item.address == nil else { throw UTMFlClashError.localOnly }
                    if case .use = action {
                        try await manager.apply(manager.file(item))
                    } else {
                        try await manager.update(item)
                    }
                case .reload:
                    guard let current = manager.activeURL else { throw UTMFlClashError.missingProfile }
                    try await manager.apply(current)
                default: break
                }
            }
            guard success else { throw manager.failure ?? UTMFlClashError.busy }
            return .init(profiles: manager.items.filter { !manager.localOnly || $0.address == nil }.map {
                Control.Profile(id: $0.id, name: $0.name, active: manager.activeURL == manager.file($0), canUpdate: $0.address != nil)
            })
        }
    }
}
#endif
