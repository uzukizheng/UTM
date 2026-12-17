// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// The same picker edits a stopped VM's draft or asks one running VM's engine.
@MainActor
struct VMFlClashNodesView: View {
    static let minimumWindowContentSize = NSSize(width: 604, height: 420)

    enum Source {
        case settings(Binding<UTMFlClashSettings>, UUID)
        case running(any UTMFlClashMachine)
    }

    let source: Source
    let vmName: String
    let close: () -> Void

    private enum Tab { case nodes, profiles, connections, monitor }
    @State private var editingOverrides = false
    @State private var tab: Tab = .nodes
    @State private var groups: [UTMFlClashGroup] = []
    @State private var draft: [String: String] = [:]
    @State private var selectedGroup: String?
    @State private var query = ""
    @State private var busy = false
    @State private var error: String?
    private enum Sort { case original, name, delay }
    @State private var sort = Sort.original
    @State private var batch: Task<Void, Never>?
    @State private var probing: Set<String> = []
    @State private var testing: String?
    @State private var delays: [String: [String: Int]] = [:]

    private var running: Bool {
        if case .running = source { return true }
        return false
    }

    private var group: UTMFlClashGroup? {
        groups.first { $0.name == selectedGroup } ?? groups.first
    }

    private func current(_ group: UTMFlClashGroup) -> String? {
        running ? group.current : draft[group.name] ?? group.current
    }

    private func isAutomatic(_ group: UTMFlClashGroup) -> Bool {
        group.isAutomatic && (running ? group.fixed : draft[group.name]) == nil
    }

    private var needsReset: Bool {
        draft.contains { name, node in
            guard let group = groups.first(where: { $0.name == name }) else { return true }
            return !group.canSelect || (!group.providers && !group.nodes.contains { $0.name == node })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "network")
                    .font(.title2)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(running ? "FlClash" : "FlClash Nodes").font(.headline)
                    Text(verbatim: vmName).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer()
                if running {
                    Picker("", selection: $tab) {
                        Text("Nodes").tag(Tab.nodes)
                        Text("Profiles").tag(Tab.profiles)
                        Text("Connections").tag(Tab.connections)
                        Text("Monitor").tag(Tab.monitor)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(minWidth: 280, idealWidth: 380, maxWidth: 416)
                    .disabled(busy || testing != nil)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .opacity(tab == .nodes ? 1 : 0)
                .allowsHitTesting(tab == .nodes)
                .help("Refresh")
                .disabled(busy || testing != nil)
            }
            .padding(16)
            Divider()
            if case .running(let vm) = source, tab == .connections {
                VMFlClashConnectionsView(vm: vm)
            } else if case .running(let vm) = source, tab == .monitor {
                VMFlClashMonitorView(vm: vm)
            } else if case .running(let vm) = source, tab == .profiles {
                VMFlClashProfilesView(manager: vm.flClashProfiles, selection: nil)
            } else {
                nodePane
            }
            Divider()
            HStack(spacing: 12) {
                if running && tab == .nodes {
                    Text("Switching exit nodes closes all existing connections for this VM.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if !running {
                    Button("Reset Selections") { draft.removeAll() }.disabled(draft.isEmpty || busy)
                    Spacer()
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                }
                if case .running(let vm) = source, let url = vm.currentFlClashProfile {
                    Spacer()
                    Button("VM Overrides…") { editingOverrides = true }
                        .disabled(busy || testing != nil)
                        .sheet(isPresented: $editingOverrides, onDismiss: {
                            if tab == .nodes { Task { await refresh() } }
                        }) {
                            VMFlClashOverridesView(manager: vm.flClashProfiles, source: url)
                        }
                }
                if case .settings(let network, _) = source {
                    Button("Done") {
                        network.wrappedValue.flClashSelections = draft
                        close()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || needsReset || error != nil)
                } else {
                    Button("Close", action: close).disabled(busy)
                }
            }
            .padding(14)
        }
        .frame(minWidth: running ? Self.minimumWindowContentSize.width : 648, maxWidth: running ? .infinity : 648,
               minHeight: running ? Self.minimumWindowContentSize.height : 468, maxHeight: running ? .infinity : 468)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear { batch?.cancel() }
        .task(id: tab) {
            batch?.cancel()
            guard tab == .nodes else { return }
            if running { delays.removeAll() }
            if case .settings(let network, _) = source {
                draft = network.wrappedValue.flClashSelections
            }
            await refresh()
            // A subscription refresh or automatic group can change while the window is open.
            while running && !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch { return }
                guard !busy, testing == nil, error == nil, case .running(let vm) = source else { continue }
                if let latest = try? await vm.flClashGroups(), !busy && testing == nil {
                    groups = latest
                }
            }
        }
    }

    @ViewBuilder private var nodePane: some View {
        if let group = group {
            HStack(spacing: 0) {
                sidebar(group)
                Divider()
                choices(group)
            }
        } else {
            VStack(spacing: 10) {
                if busy {
                    ProgressView()
                } else if error == nil {
                    Image(systemName: "rectangle.stack").font(.title2)
                    Text("No visible proxy groups in this profile.")
                    Text("Add a select group to the YAML and reference it in your rules.")
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if let error = error {
            Text(verbatim: error).foregroundColor(.red).frame(maxWidth: .infinity, alignment: .leading).padding(12)
        } else if !running && needsReset {
            Text("A saved node is missing. Choose a replacement or reset your selections.")
                .foregroundColor(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }

    private func sidebar(_ selected: UTMFlClashGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Proxy Groups").font(.subheadline.weight(.medium)).foregroundColor(.secondary)
                .padding(.leading, 10)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(groups) { item in
                        let active = item.id == selected.id
                        Button {
                            selectedGroup = item.name
                            query = ""
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.name).fontWeight(.medium)
                                if let name = current(item) {
                                    Text(verbatim: name).font(.caption).foregroundColor(.secondary)
                                } else {
                                    Text(verbatim: item.kind).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 7).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(testing != nil || busy)
                        .help(item.name)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 14)
        .frame(width: 182)
        .background(Color.primary.opacity(0.025))
    }

    private func choices(_ group: UTMFlClashGroup) -> some View {
        var filtered = group.nodes.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.kind.localizedCaseInsensitiveContains(query) }
        if sort == .name {
            filtered.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } else if sort == .delay {
            let values = delays[group.name] ?? [:]
            func latency(_ node: UTMFlClashGroup.Node) -> Int {
                guard let n = values[node.name] else { return Int.max - 1 }
                return n >= 0 ? n : Int.max
            }
            filtered.sort { latency($0) < latency($1) }
        }
        let visible = filtered
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: group.name).font(.headline).lineLimit(1)
                Text(verbatim: group.kind).font(.caption).foregroundColor(.secondary)
                Spacer()
                Picker("", selection: $sort) {
                    Text("Original").tag(Sort.original)
                    Text("Name").tag(Sort.name)
                    if running { Text("Latency").tag(Sort.delay) }
                }.labelsHidden().frame(width: 103)
                if running {
                    Button(batch == nil ? "Test All" : "Stop") {
                        if let task = batch { task.cancel() } else { testAll(group, nodes: visible) }
                    }.disabled(busy || testing != nil || visible.isEmpty)
                }
                if group.isAutomatic {
                    Button("Automatic") { choose(group, node: "") }
                        .disabled(isAutomatic(group) || busy || testing != nil)
                }
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Search nodes", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            if !group.canSelect {
                Text("This group balances traffic automatically.").font(.caption).foregroundColor(.secondary)
            } else if isAutomatic(group) {
                Text("Automatic selection is active. Pick a node to pin it.").font(.caption).foregroundColor(.secondary)
            }
            if !running && group.providers {
                Text("Provider nodes are available in the running virtual machine.").font(.caption).foregroundColor(.secondary)
            }
            ScrollView {
                if visible.isEmpty {
                    Text("No matching nodes").foregroundColor(.secondary).padding()
                }
                LazyVGrid(columns: [.init(.flexible(), spacing: 10), .init(.flexible())], spacing: 10) {
                    ForEach(visible) { node in
                        card(group, node: node)
                    }
                }
                .padding(1)
            }
            .id(group.id)
            .onChange(of: group.id) { _ in batch?.cancel() }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func card(_ group: UTMFlClashGroup, node: UTMFlClashGroup.Node) -> some View {
        let selected = current(group) == node.name
        let icon = selected ? "checkmark.circle.fill" : "circle"
        return HStack(spacing: 6) {
            Button { choose(group, node: node.name) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: node.name).fontWeight(.medium).lineLimit(1)
                    HStack(spacing: 5) {
                        if group.canSelect {
                            Image(systemName: icon).foregroundColor(selected ? .accentColor : .secondary)
                        }
                        Text(verbatim: node.kind.uppercased()).foregroundColor(.secondary).lineLimit(1)
                    }.font(.caption)
                }
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!group.canSelect || busy || testing != nil)
            .help(node.name)
            if running && !["REJECT", "REJECT-DROP", "PASS"].contains(node.name) {
                Button { test(group, node: node) } label: {
                    if testing == node.name || probing.contains(node.name) {
                        ProgressView().controlSize(.small)
                    } else if let delay = delays[group.name]?[node.name] {
                        if delay >= 0 {
                            Text(verbatim: "\(delay) ms").monospacedDigit()
                        } else {
                            Text("Failed").foregroundColor(.red)
                        }
                    } else {
                        Image(systemName: "speedometer")
                    }
                }
                .font(.caption)
                .buttonStyle(.borderless)
                .help("Test latency through this node")
                .disabled(busy || testing != nil || batch != nil)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Color.accentColor.opacity(0.09) : Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: selected ? 1.5 : 1))
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            switch source {
            case .running(let vm):
                groups = try await vm.flClashGroups()
            case .settings(let network, let id):
                guard let url = network.wrappedValue.flClashProfileURL else { throw UTMFlClashError.missingProfile }
                groups = try await UTMFlClashNetwork.preview(url, vmID: id)
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func choose(_ group: UTMFlClashGroup, node: String) {
        guard !busy && testing == nil, current(group) != node || isAutomatic(group) else { return }
        switch source {
        case .settings:
            draft[group.name] = node.isEmpty ? nil : node
        case .running(let vm):
            busy = true
            Task {
                defer { busy = false }
                do {
                    groups = try await vm.selectFlClashNode(group: group.name, node: node)
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                    if let latest = try? await vm.flClashGroups() { groups = latest }
                }
            }
        }
    }

    private func testAll(_ group: UTMFlClashGroup, nodes: [UTMFlClashGroup.Node]) {
        guard case .running(let vm) = source, batch == nil else { return }
        let names = nodes.map(\.name).filter { !["REJECT", "REJECT-DROP", "PASS"].contains($0) }
        batch = Task {
            defer { batch = nil; probing.removeAll() }
            for start in stride(from: 0, to: names.count, by: 4) {
                guard !Task.isCancelled else { return }
                let slice = names[start..<min(start + 4, names.count)]
                probing = Set(slice)
                await withTaskGroup(of: (String, Int).self) { jobs in
                    for name in slice {
                        jobs.addTask {
                            let value = try? await vm.flClashDelay(group: group.name, node: name)
                            return (name, value ?? -1)
                        }
                    }
                    for await (name, value) in jobs where !Task.isCancelled {
                        delays[group.name, default: [:]][name] = value
                        probing.remove(name)
                    }
                }
            }
        }
    }

    private func test(_ group: UTMFlClashGroup, node: UTMFlClashGroup.Node) {
        guard case .running(let vm) = source, testing == nil else { return }
        testing = node.name
        Task {
            defer { testing = nil }
            do {
                delays[group.name, default: [:]][node.name] = try await vm.flClashDelay(group: group.name, node: node.name)
                groups = try await vm.flClashGroups()
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
