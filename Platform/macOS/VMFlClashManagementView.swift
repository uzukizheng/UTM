// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct VMFlClashSubscriptionSheet: View {
    @StateObject private var manager: UTMFlClashProfiles
    @Binding var selection: UTMFlClashSettings
    let vmName: String
    @Environment(\.dismiss) private var dismiss

    init(vmID: UUID, selection: Binding<UTMFlClashSettings>, vmName: String) {
        _manager = StateObject(wrappedValue: UTMFlClashProfiles(vmID: vmID))
        _selection = selection
        self.vmName = vmName
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Profiles").font(.headline)
                Text(verbatim: vmName).foregroundColor(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(manager.working)
            }.padding()
            Divider()
            VMFlClashProfilesView(manager: manager, selection: $selection)
        }
        .frame(width: 610, height: 420)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@MainActor
struct VMFlClashProfilesView: View {
    @ObservedObject var manager: UTMFlClashProfiles
    let selection: Binding<UTMFlClashSettings>?
    @State private var backup = false
    @State private var editing: Editor?
    @State private var document: Document?
    @State private var deleting: UTMFlClashSubscription?
    @State private var importing = false
    @State private var resetting = false
    @State private var confirmRemote = false

    private struct Document: Identifiable {
        let id = UUID()
        let source: URL?
        var original: UTMFlClashSubscription?
    }

    private struct Editor: Identifiable {
        let id = UUID()
        let item: UTMFlClashSubscription?
    }

    private var active: URL? { selection?.wrappedValue.flClashProfileURL ?? manager.activeURL }

    private var sourceControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Local profiles only", isOn: Binding(get: { manager.localOnly }, set: { enabled in
                if enabled {
                    Task { await manager.perform { try await manager.setLocalOnly(true) } }
                } else {
                    confirmRemote = true
                }
            })).toggleStyle(.switch)
            if manager.localOnly {
                Text("Only local YAML and manual edits are allowed. Subscriptions, cached subscriptions and external lists are blocked.")
                    .font(.caption).foregroundColor(.secondary)
                if manager.items.contains(where: { $0.address != nil && manager.file($0) == active }) {
                    Text("The selected subscription is blocked. Select a local profile before starting this VM.")
                        .font(.caption).foregroundColor(.orange)
                }
            } else {
                Text("This VM can download subscription rules and nodes. Switch to a local profile before enabling local-only mode.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .alert("Allow remote profiles for this VM?", isPresented: $confirmRemote) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Remote Profiles") {
                Task { await manager.perform { try await manager.setLocalOnly(false) } }
            }
        } message: {
            Text("Remote profiles can change rules, nodes and DNS settings. Changing this setting reconnects a running VM.")
        }
    }

    private func use(_ url: URL) {
        if let selection = selection {
            selection.wrappedValue.setFlClashProfile(url)
        } else {
            Task { await manager.perform { try await manager.apply(url) } }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sourceControl
            Divider()
            if selection == nil, let subnet = manager.activeSubnet {
                Text("Guest \(subnet.guest) · Gateway and DNS \(subnet.gateway) · \(subnet.cidr)")
                    .font(.caption.monospacedDigit()).foregroundColor(.secondary).textSelection(.enabled)
            }
            if selection == nil, let active = active {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Active Profile").font(.caption).foregroundColor(.secondary)
                        if let item = manager.items.first(where: { manager.file($0) == active }) {
                            Text(verbatim: item.name).fontWeight(.medium).lineLimit(1)
                        } else {
                            Text(verbatim: active.lastPathComponent).fontWeight(.medium).lineLimit(1)
                        }
                    }
                    Spacer()
                    Button("Edit Copy…") { document = Document(source: active) }
                    Button("Choose YAML…") { importing = true }
                    Button("Reload") { use(active) }
                    Menu {
                        Button("Reset selections and reload…") { resetting = true }
                    } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.yaml]) { result in
                    if case .success(let url) = result {
                        Task {
                            await manager.perform {
                                let file = try UTMRegistryEntry.File(url: url, isReadOnly: true)
                                try await manager.apply(file.url)
                            }
                        }
                    }
                }
                .alert("Reset selections and reload?", isPresented: $resetting) {
                    Button("Cancel", role: .cancel) {}
                    Button("Reload", role: .destructive) {
                        Task { await manager.perform { try await manager.apply(active, reset: true) } }
                    }
                } message: { Text("This VM will use the default nodes in the active profile.") }
                if manager.items.contains(where: { manager.file($0) == active && $0.address != nil }) {
                    Text("Reload uses the cached profile. Update and Apply downloads a fresh copy.")
                        .font(.caption).foregroundColor(.secondary)
                } else if !UTMFlClashSubscription.isManaged(active) {
                    Text("Local YAML changes apply automatically. Rule changes disconnect only connections whose route changes.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Divider()
            }
            HStack {
                Text("Profiles").font(.headline)
                if manager.working { ProgressView().controlSize(.small) }
                Spacer()
                Button { backup = true } label: {
                    Image(systemName: "externaldrive")
                }.help("Backup and Restore")
                if !manager.localOnly {
                    Button("Update All") {
                        Task { await manager.perform { try await manager.updateAll() } }
                    }.disabled(!manager.items.contains { $0.address != nil })
                    Button { editing = Editor(item: nil) } label: {
                        Label("Add Subscription…", systemImage: "plus")
                    }
                }
                Button("New YAML…") { document = Document(source: nil) }
            }
            if manager.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.title)
                    if manager.localOnly {
                        Text("Create a local YAML profile or choose a file in Network settings.")
                    } else {
                        Text("No subscriptions or local copies")
                        Text("Import a Clash YAML or node subscription URL.").foregroundColor(.secondary)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(manager.items) { item in
                            row(item)
                            Divider()
                        }
                    }
                }
            }
            if let error = manager.error {
                Text(verbatim: error).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            } else if let applied = manager.lastApplied {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("Applied")
                    Text(applied, style: .time)
                }.font(.caption)
            } else if !manager.localOnly {
                Text("Only the active subscription updates automatically while the VM runs.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(18)
        .disabled(manager.working)
        .task { await manager.load() }
        .sheet(isPresented: $backup) {
            VMFlClashBackupView(manager: manager, selection: selection)
        }
        .sheet(item: $editing) { editor in
            VMFlClashSubscriptionEditor(manager: manager, original: editor.item)
        }
        .sheet(item: $document) { doc in
            VMFlClashYAMLEditor(manager: manager, source: doc.source, original: doc.original)
        }
        .alert("Delete this profile?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task { await manager.perform { try manager.remove(item, active: active) } }
            }
        } message: { item in Text(verbatim: item.name) }
    }

    private func row(_ item: UTMFlClashSubscription) -> some View {
        let url = manager.file(item)
        let chosen = active == url
        let blocked = manager.localOnly && item.address != nil
        return HStack(spacing: 10) {
            Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                .foregroundColor(chosen ? .accentColor : .secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.name).fontWeight(.medium).lineLimit(1)
                HStack(spacing: 5) {
                    if let address = item.address {
                        Text(verbatim: address.host ?? "").lineLimit(1)
                        Text("·")
                        if item.intervalHours == 0 { Text("Manual") } else { Text("Every \(item.intervalHours) hours") }
                    } else {
                        Text("Local Copy")
                    }
                    Text("·")
                    Text("Updated")
                    Text(item.updated, format: .dateTime.month().day().hour().minute())
                }.foregroundColor(.secondary).font(.caption)
                if let usage = item.usage {
                    HStack {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: usage.used, countStyle: .file))
                        if let total = usage.total {
                            Text(verbatim: "/ " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                        }
                        if let date = usage.expires {
                            Text("Expires")
                            Text(date, style: .date).foregroundColor(date < Date() ? .red : .secondary)
                        }
                    }.font(.caption).foregroundColor(.secondary)
                }
            }
            Spacer()
            if blocked {
                Label("Blocked", systemImage: "lock.fill").foregroundColor(.secondary)
            } else {
                if !chosen {
                    Button("Use") { use(url) }
                }
                if item.address != nil {
                    Button(chosen && selection == nil ? "Update and Apply" : "Update") {
                        Task { await manager.perform { try await manager.update(item) } }
                    }
                } else {
                    Button("Edit…") { document = Document(source: url, original: item) }
                }
            }
            Menu {
                if !blocked {
                    if item.address != nil {
                        Button("Edit…") { editing = Editor(item: item) }
                    }
                    Button("Edit Copy…") { document = Document(source: url) }
                }
                Button("Delete", role: .destructive) { deleting = item }.disabled(chosen)
            } label: {
                Image(systemName: "ellipsis.circle")
            }.menuStyle(.borderlessButton).fixedSize()
        }.padding(.vertical, 11).padding(.horizontal, 2)
    }
}

@MainActor
private struct VMFlClashSubscriptionEditor: View {
    @ObservedObject var manager: UTMFlClashProfiles
    let original: UTMFlClashSubscription?
    @State private var name = ""
    @State private var address = ""
    @State private var interval = 24
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(original == nil ? "Add Subscription" : "Edit Subscription").font(.headline)
            Form {
                TextField("Name", text: $name)
                SecureField("Subscription URL", text: $address)
                Picker("Auto Update", selection: $interval) {
                    Text("Manual").tag(0)
                    ForEach([1, 6, 12, 24, 168], id: \.self) { hours in
                        Text("Every \(hours) hours").tag(hours)
                    }
                }
            }
            Text("Your Mac downloads the subscription. The link and cached profile stay in this app’s local data.")
                .font(.caption).foregroundColor(.secondary)
            if let message = message { Text(verbatim: message).foregroundColor(.red) }
            HStack {
                if manager.working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Download and Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 456).disabled(manager.working)
        .interactiveDismissDisabled(manager.working)
        .onAppear {
            if let item = original {
                name = item.name
                address = item.address?.absoluteString ?? ""
                interval = item.intervalHours
            }
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              !trimmed.isEmpty, UTMFlClashSubscription.validAddress(url) else {
            message = UTMFlClashError.invalidSubscription.localizedDescription
            return
        }
        let item = UTMFlClashSubscription(id: original?.id ?? UUID(), name: trimmed, address: url, intervalHours: interval, updated: Date())
        Task {
            if await manager.perform({ try await manager.update(item) }) {
                dismiss()
            } else {
                message = manager.error
            }
        }
    }
}

@MainActor
struct VMFlClashConnectionsView: View {
    typealias Row = UTMFlClashConnections.Row
    let vm: any UTMFlClashMachine
    @State private var snapshot = UTMFlClashConnections(rows: [], upload: 0, download: 0)
    @State private var query = ""
    @State private var network = ""
    @State private var selected: UInt64?
    @State private var confirmAll = false
    @State private var updating = false
    @State private var error: String?

    private var rows: [Row] {
        snapshot.rows.filter { row in
            (network.isEmpty || row.network == network) &&
                (query.isEmpty || [row.destination, row.source, row.ip ?? "", row.route, row.match]
                    .contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    var body: some View {
        let filtered = rows
        let active = filtered.first { $0.id == selected }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Text("\(filtered.count) active connections").font(.headline)
                Spacer()
                Label(bytes(snapshot.upload), systemImage: "arrow.up").foregroundColor(.secondary)
                Label(bytes(snapshot.download), systemImage: "arrow.down").foregroundColor(.secondary)
                Button("Disconnect All…") { confirmAll = true }
                    .disabled(updating || snapshot.rows.isEmpty)
            }
            HStack {
                TextField("Filter by host, IP, rule or node", text: $query)
                Picker("", selection: $network) {
                    Text("All").tag("")
                    Text(verbatim: "TCP").tag("tcp")
                    Text(verbatim: "UDP").tag("udp")
                }.pickerStyle(.segmented).frame(width: 170)
            }
            Table(filtered, selection: $selected) {
                TableColumn("Destination") { row in
                    Text(verbatim: row.destination).help(row.destination)
                }.width(min: 125, ideal: 195)
                TableColumn("Protocol") { row in
                    Text(verbatim: row.network.uppercased())
                }.width(60)
                TableColumn("Proxy Chain") { row in
                    Text(verbatim: row.route).help(row.route)
                }.width(min: 100, ideal: 150)
                TableColumn("Rule") { row in
                    Text(verbatim: row.rule).help(row.match)
                }.width(min: 58, ideal: 85)
                TableColumn("Upload") { row in
                    Text(verbatim: bytes(row.upload))
                }.width(72)
                TableColumn("Download") { row in
                    Text(verbatim: bytes(row.download))
                }.width(72)
            }
            .overlay {
                if filtered.isEmpty {
                    Text("No matching connections").foregroundColor(.secondary)
                }
            }
            HStack {
                if let error = error {
                    Text(verbatim: error).foregroundColor(.red)
                } else if let row = active {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "\(row.source) → \(row.ip ?? row.host):\(row.port)   ·   \(row.match)")
                            .lineLimit(1).textSelection(.enabled)
                        HStack {
                            Text(verbatim: row.route).lineLimit(1)
                            Text("·")
                            Text(Date(timeIntervalSince1970: row.started), style: .relative)
                        }.font(.caption).foregroundColor(.secondary)
                    }
                } else {
                    Text("Select a connection to see its route.").foregroundColor(.secondary)
                }
                Spacer()
                Button("Disconnect") {
                    if let id = active?.id { Task { await disconnect(id) } }
                }.disabled(active == nil || updating)
            }.frame(height: 38)
        }
        .padding(16)
        .task {
            while !Task.isCancelled {
                if !updating { await refresh() }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
        .alert("Disconnect all connections for this VM?", isPresented: $confirmAll) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect All", role: .destructive) { Task { await disconnect(nil) } }
        } message: {
            Text("This includes connections hidden by the filter and may interrupt transfers.")
        }
    }

    private func refresh() async {
        do {
            let latest = try await vm.flClashConnections()
            guard !Task.isCancelled else { return }
            snapshot = latest
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func disconnect(_ id: UInt64?) async {
        guard !updating else { return }
        updating = true
        defer { updating = false }
        do {
            try await vm.disconnectFlClash(id)
            selected = nil
            await refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

@MainActor
private struct VMFlClashYAMLEditor: View {
    @ObservedObject var manager: UTMFlClashProfiles
    let source: URL?
    let original: UTMFlClashSubscription?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var yaml = ""
    @State private var loaded = false
    @State private var message: String?
    @State private var valid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("YAML").font(.headline)
                TextField("Name", text: $name)
                if manager.working { ProgressView().controlSize(.small) }
            }
            Text("This editor saves a private copy. Choose Use to activate a new copy. YAML may include credentials.")
                .font(.caption).foregroundColor(.secondary)
            TextEditor(text: $yaml).font(.system(.body, design: .monospaced)).padding(6)
                .background(Color(nsColor: .textBackgroundColor)).cornerRadius(6)
                .onChange(of: yaml) { _ in valid = false; message = nil }
            if let message = message { Text(verbatim: message).foregroundColor(.red).font(.caption) }
            HStack {
                Button("Check") {
                    Task {
                        let data = Data(yaml.utf8)
                        valid = await manager.perform { _ = try await UTMFlClashNetwork.normalizeSubscription(data, localOnly: manager.localOnly) }
                        message = manager.error
                    }
                }
                if valid { Image(systemName: "checkmark.circle.fill").foregroundColor(.green) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(!loaded || name.isEmpty || yaml.isEmpty)
            }
        }
        .padding(18).frame(width: 674, height: 468).disabled(manager.working).interactiveDismissDisabled()
        .task {
            do {
                if let source = source {
                    let allowRemote = !manager.localOnly
                    let data = try await UTMFlClashNetwork.background {
                        try UTMFlClashNetwork.readProfile(source, allowRemote: allowRemote)
                    }
                    guard let text = String(data: data, encoding: .utf8) else { throw UTMFlClashError.invalidProfile }
                    yaml = text
                    name = original?.name ?? manager.items.first(where: { manager.file($0) == source }).map { $0.name + " (2)" } ?? source.lastPathComponent
                } else {
                    yaml = "mode: rule\nrules:\n  - MATCH,REJECT\n"
                }
                loaded = true
            } catch { message = error.localizedDescription }
        }
    }

    private func save() {
        let local = UTMFlClashSubscription(id: original?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                           address: nil, intervalHours: 0, updated: Date())
        Task {
            if await manager.perform({ try await manager.save(local, data: Data(yaml.utf8)) }) {
                dismiss()
            } else { message = manager.error }
        }
    }
}
