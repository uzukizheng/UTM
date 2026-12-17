// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct UTMFlClashGroup: Codable, Identifiable {
    struct Node: Codable, Identifiable {
        let name: String
        let kind: String
        var id: String { name }
    }

    let name: String
    let kind: String
    let current: String?
    let fixed: String?
    let providers: Bool
    let nodes: [Node]
    var id: String { name }
    var isAutomatic: Bool { ["URLTest", "Fallback", "Smart"].contains(kind) }
    var canSelect: Bool { kind == "Selector" || isAutomatic }
}

struct UTMFlClashConnections: Codable {
    struct Row: Identifiable, Codable {
        let id: UInt64
        let network: String
        let source: String
        let host: String
        let ip: String?
        let port: Int
        let rule: String
        let payload: String
        let chain: [String]
        let started: TimeInterval
        let upload: Int64
        let download: Int64

        var destination: String { "\(host.isEmpty ? ip ?? "–" : host):\(port)" }
        var route: String { chain.joined(separator: " → ") }
        var match: String { payload.isEmpty ? rule : "\(rule) · \(payload)" }
    }

    let rows: [Row]
    let upload: Int64
    let download: Int64
}


@MainActor
struct UTMRemoteFlClash: View {
    typealias Control = UTMRemoteMessageServer.FlClashControl
    private let serverProvider: () -> UTMRemoteClient.Remote?
    let id: UUID
    let name: String
    let close: () -> Void

    init(server: @escaping () -> UTMRemoteClient.Remote?, id: UUID, name: String, close: @escaping () -> Void) {
        self.serverProvider = server
        self.id = id
        self.name = name
        self.close = close
    }

    init(server: UTMRemoteClient.Remote, id: UUID, name: String, close: @escaping () -> Void) {
        self.init(server: { server }, id: id, name: name, close: close)
    }

    private enum Page { case nodes, profiles, connections }
    @State private var page = Page.nodes
    @State private var rows: [UTMFlClashConnections.Row] = []
    @State private var groups: [UTMFlClashGroup] = []
    @State private var profiles: [Control.Profile] = []
    @State private var search = ""
    @State private var pending = false
    @State private var failed = false
    @State private var requestVersion = 0
    @State private var activeTask: Task<Void, Never>?
    @State private var delays: [String: [String: Int]] = [:]
    @State private var testingDelays: Set<String> = []
    #if os(macOS)
    static let minimumWindowContentSize = NSSize(width: 440, height: 340)
    #endif

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "network").foregroundColor(.accentColor)
                Text(verbatim: name).font(.headline).lineLimit(1)
                Spacer()
                if pending || !testingDelays.isEmpty { ProgressView().controlSize(.small) }
                Button { refresh() } label: { Image(systemName: "arrow.clockwise") }.disabled(pending)
                Button("Done") {
                    activeTask?.cancel()
                    close()
                }
            }
            Picker("", selection: $page) {
                Text("Nodes").tag(Page.nodes)
                Text("Profiles").tag(Page.profiles)
                Text("Connections").tag(Page.connections)
            }.pickerStyle(.segmented).labelsHidden().disabled(pending)
            if failed {
                Text("Check that this VM is running in FlClash mode and refresh.").font(.caption).foregroundColor(.orange)
            }
            if page == .nodes {
                Text("Switching exit nodes closes all existing connections for this VM.").font(.caption)
            }
            TextField("Filter", text: $search).textFieldStyle(.roundedBorder)
            List {
                switch page {
                case .nodes: nodes
                case .profiles: profileList
                case .connections: connections
                }
            }.buttonStyle(.borderless).disabled(pending)
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: Self.minimumWindowContentSize.width, maxWidth: .infinity,
               minHeight: Self.minimumWindowContentSize.height, maxHeight: .infinity)
        #endif
        .task(id: page) {
            guard page == .connections else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: failed ? 5_000_000_000 : 1_000_000_000) } catch { return }
                guard !pending else { continue }
                guard let server = serverProvider() else {
                    failed = true
                    continue
                }
                let version = requestVersion
                do {
                    let reply = try await UTMRemoteClient.withDeadline(10) {
                        try await server.flClash(id: id, action: .connections)
                    }
                    guard !Task.isCancelled, version == requestVersion else { continue }
                    if let list = reply.connections {
                        rows = list.rows
                        failed = false
                    }
                } catch {
                    if !Task.isCancelled && version == requestVersion { failed = true }
                }
            }
        }
        .onAppear(perform: refresh)
        .onDisappear { activeTask?.cancel() }
        .onChange(of: page) { _ in search = ""; refresh() }
    }

    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedCaseInsensitiveContains(search) }

    @ViewBuilder private var nodes: some View {
        ForEach(groups) { group in
            Section(header: Text(verbatim: group.name + " · " + group.kind)) {
                if group.isAutomatic {
                    Button("Automatic") { send(.select(group: group.name, node: "", reconnect: true)) }
                        .disabled(group.fixed == nil)
                }
                ForEach(group.nodes.filter { matches($0.name + " " + $0.kind) }) { node in
                    HStack {
                        Button {
                            send(.select(group: group.name, node: node.name, reconnect: true))
                        } label: {
                            HStack {
                                Image(systemName: group.current == node.name ? "checkmark.circle.fill" : "circle")
                                Text(verbatim: node.name).lineLimit(2)
                                Spacer()
                            }.contentShape(Rectangle())
                        }.disabled(!group.canSelect)
                        if !["REJECT","REJECT-DROP","PASS"].contains(node.name) {
                            let delayKey = "\(group.name)\0\(node.name)"
                            if testingDelays.contains(delayKey) {
                                ProgressView().controlSize(.small)
                            } else {
                                Button { measureDelay(group: group.name, node: node.name) } label: {
                                    if let ms = delays[group.name]?[node.name] {
                                        if ms >= 0 { Text(verbatim: "\(ms) ms") } else { Text("Failed") }
                                    } else { Image(systemName: "speedometer") }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var profileList: some View {
        Button("Reload") { send(.reload) }
        ForEach(profiles.filter { matches($0.name) }) { profile in
            HStack {
                Text(verbatim: profile.name)
                Spacer()
                if profile.canUpdate { Button("Update") { send(.update(profile.id)) } }
                if profile.active {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.accentColor)
                } else {
                    Button("Use") { send(.use(profile.id)) }
                }
            }
        }
    }

    @ViewBuilder private var connections: some View {
        ForEach(rows.filter { matches($0.destination + " " + $0.route + " " + $0.match) }) { item in
            HStack {
                VStack(alignment: .leading) {
                    Text(verbatim: item.destination)
                    Text(verbatim: "\(item.network) · \(item.route) · \(item.match)").font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button { send(.disconnect(item.id)) } label: { Image(systemName: "xmark.circle") }
            }
        }
    }

    private func refresh() {
        switch page {
        case .nodes: send(.groups)
        case .profiles: send(.profiles)
        case .connections: send(.connections)
        }
    }

    private func measureDelay(group: String, node: String) {
        let key = "\(group)\0\(node)"
        guard !testingDelays.contains(key), let server = serverProvider() else {
            if serverProvider() == nil { failed = true }
            return
        }
        testingDelays.insert(key)
        Task {
            defer { testingDelays.remove(key) }
            do {
                let reply = try await UTMRemoteClient.withDeadline(10) {
                    try await server.flClash(id: id, action: .delay(group: group, node: node))
                }
                guard !Task.isCancelled else { return }
                delays[group, default: [:]][node] = reply.delay ?? -1
            } catch {
                if !Task.isCancelled {
                    delays[group, default: [:]][node] = -1
                }
            }
        }
    }

    private func send(_ action: Control.Action) {
        guard !pending else { return }
        guard let server = serverProvider() else {
            failed = true
            return
        }
        requestVersion &+= 1
        let version = requestVersion
        pending = true
        failed = false
        let deadline: Double
        switch action {
        case .update, .reload, .use:
            deadline = 30
        default:
            deadline = 15
        }
        activeTask?.cancel()
        activeTask = Task {
            defer {
                if version == requestVersion {
                    pending = false
                }
            }
            do {
                let reply = try await UTMRemoteClient.withDeadline(deadline) {
                    try await server.flClash(id: id, action: action)
                }
                guard !Task.isCancelled, version == requestVersion else { return }
                if let list = reply.groups { groups = list }
                if let list = reply.profiles { profiles = list; delays.removeAll() }
                if let list = reply.connections { rows = list.rows }
            } catch is CancellationError {
                return
            } catch {
                if version == requestVersion {
                    failed = true
                }
            }
        }
    }
}
