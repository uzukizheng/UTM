// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

@MainActor
struct VMFlClashOverridesView: View {
    typealias Edits = UTMFlClashOverrides
    @StateObject private var manager: UTMFlClashProfiles
    let source: URL
    let selection: Binding<UTMFlClashSettings>?
    @Environment(\.dismiss) private var dismiss
    @State private var edits = Edits()
    @State private var preview: Edits.Result?
    @State private var tab = Section.rules
    @State private var message: String?
    @State private var loaded = false
    @State private var reset = false
    @State private var confirm = false
    @State private var ruleEditor: RuleEdit?
    @State private var showBuilder = false
    @State private var showHostDNS = false
    @State private var directDomains: [String] = []
    @State private var targets: [String] = []

    private enum Section { case rules, nodes, groups, privacy, dns, options, script, preview }
    private struct RuleEdit: Identifiable {
        let id = UUID()
        let index: Int?
    }

    init(manager: @autoclosure @escaping () -> UTMFlClashProfiles, source: URL, selection: Binding<UTMFlClashSettings>? = nil) {
        _manager = StateObject(wrappedValue: manager())
        self.source = source
        self.selection = selection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("VM Overrides").font(.headline)
                Spacer()
                Picker("Mode", selection: $edits.mode) {
                    Text("Rule").tag(Edits.Mode.rule)
                    Text("Global Proxy").tag(Edits.Mode.global)
                    Text("Direct").tag(Edits.Mode.direct)
                }.frame(width: 198)
                if edits.mode == .global {
                    TextField("Proxy or group", text: $edits.target).frame(width: 155)
                    targetMenu($edits.target, names: targets)
                }
            }
            Text("Saved on this Mac for this VM across profile updates and switches. The source file stays unchanged.")
                .font(.caption).foregroundColor(.secondary)
            Picker("", selection: $tab) {
                Text("Rules").tag(Section.rules)
                Text("Proxies").tag(Section.nodes)
                Text("Groups").tag(Section.groups)
                Text("Leak Protection").tag(Section.privacy)
                Text("DNS").tag(Section.dns)
                Text("Advanced").tag(Section.options)
                Text("Script").tag(Section.script)
                Text("Preview").tag(Section.preview)
            }.pickerStyle(.segmented).labelsHidden()
            editor.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let message = message {
                Text(verbatim: message).foregroundColor(.red).font(.caption).fixedSize(horizontal: false, vertical: true)
            } else if edits.mode != .rule && tab != .privacy {
                Text("Only the selected mode applies. Return to Rule to use your custom rules.").foregroundColor(.orange).font(.caption)
            }
            Divider()
            HStack {
                Button("Clear Overrides") { edits = Edits(); loaded = true; message = nil }
                Toggle("Reset node selections", isOn: $reset).toggleStyle(.checkbox)
                Spacer()
                if manager.working { ProgressView().controlSize(.small) }
                if preview != nil { Image(systemName: "checkmark.circle.fill").foregroundColor(.green) }
                Button("Check") { Task { await check() } }.disabled(!loaded)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    if edits.mode == .direct { confirm = true } else { save() }
                }.disabled(!loaded).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 712, height: 492)
        .disabled(manager.working)
        .interactiveDismissDisabled()
        .alert("Use direct routing for this VM?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Direct", role: .destructive) { save() }
        } message: { Text("This adds MATCH,DIRECT. Enabled leak protections still take precedence.") }
        .sheet(item: $ruleEditor) { rule in
            VMFlClashRuleEditor(original: rule.index.map { edits.rules[$0] }, targets: targets) { text in
                if let index = rule.index { edits.rules[index] = text } else { edits.rules.append(text) }
            }
        }
        .sheet(isPresented: $showHostDNS) {
            VMFlClashHostDNSView(privacy: $edits.privacy, suggestions: directDomains)
        }
        .sheet(isPresented: $showBuilder) {
            VMFlClashProxyEditor(group: tab == .groups, targets: targets) { line in
                if tab == .groups {
                    edits.groups = append(line, to: edits.groups, key: "proxy-groups")
                } else {
                    edits.nodes = append(line, to: edits.nodes, key: "proxies")
                }
            }
        }
        .task {
            let id = manager.vmID
            do {
                edits = try await UTMFlClashNetwork.background { try Edits.read(id) }
                loaded = true
                await check()
            } catch { message = error.localizedDescription }
        }
        .onChange(of: edits) { _ in preview = nil; message = nil }
        .onChange(of: tab) { page in
            if page == .preview { Task { await check() } }
        }
    }

    private func append(_ line: String, to text: String, key: String) -> String {
        let header = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? key + ":" : text
        return header + "\n  - " + line + "\n"
    }

    @ViewBuilder private var editor: some View {
        switch tab {
        case .rules:
            VStack(alignment: .leading) {
                HStack {
                    Text("First match wins. Custom rules run before profile rules.").foregroundColor(.secondary)
                    Spacer()
                    Button("Add Rule…") { ruleEditor = RuleEdit(index: nil) }
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(edits.rules.indices, id: \.self) { index in
                            HStack {
                                Text(verbatim: String(index + 1)).foregroundColor(.secondary).frame(width: 28)
                                Text(verbatim: edits.rules[index]).font(.system(.body, design: .monospaced)).lineLimit(2)
                                Spacer()
                                Button { edits.rules.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }.disabled(index == 0)
                                Button { edits.rules.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }.disabled(index + 1 >= edits.rules.count)
                                Button { ruleEditor = RuleEdit(index: index) } label: { Image(systemName: "pencil") }
                                Button { edits.rules.remove(at: index) } label: { Image(systemName: "trash") }
                            }.buttonStyle(.borderless).padding(9)
                            Divider()
                        }
                    }
                }.background(Color(nsColor: .textBackgroundColor)).cornerRadius(6)
            }
        case .nodes, .groups:
            VStack(alignment: .leading) {
                HStack {
                    Text("Add or replace by name. Use remove: true to delete a source entry.").foregroundColor(.secondary)
                    Spacer()
                    Button(tab == .groups ? "Add Group…" : "Add Proxy…") { showBuilder = true }
                }
                code(tab == .groups ? $edits.groups : $edits.nodes)
            }
        case .privacy:
            privacyPane
        case .dns:
            snippet($edits.dns, sample: "dns:\n  enable: true\n  nameserver:\n    - https://1.1.1.1/dns-query\n  nameserver-policy:\n    example.org: https://9.9.9.9/dns-query\n")
        case .options:
            snippet($edits.settings, sample: "sniffer:\n  enable: true\nunified-delay: true\ntcp-concurrent: true\nlog-level: info\n")
        case .script:
            VStack(alignment: .leading) {
                Text("Only run trusted scripts. The script can read and change the entire profile before your other edits.")
                    .font(.caption).foregroundColor(.orange)
                snippet($edits.script, sample: "function main(config) {\n  config['unified-delay'] = true;\n  return config;\n}\n")
            }
        case .preview:
            VStack(alignment: .leading) {
                Text("Preview before leak protection. YAML may contain credentials. Host listeners and system TUN stay disabled.").foregroundColor(.orange)
                code(.constant(preview?.text ?? ""))
            }
        }
    }

    private var privacyPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Intranet DNS Whitelist…") {
                        Task {
                            if preview == nil { await check() }
                            showHostDNS = true
                        }
                    }
                    Text("\(edits.privacy.hostDomainEntries.count) entries").foregroundColor(.secondary)
                }
                Text("Optional exceptions use Mac DNS even for subscriptions. If Mac DNS fails, the query fails.")
                    .foregroundColor(.secondary)
                Divider()
                Toggle("DNS leak protection", isOn: $edits.privacy.dns)
                    .toggleStyle(.switch).font(.headline)
                Text("Local DOMAIN and DOMAIN-SUFFIX rules with DIRECT use Mac DNS. Proxy rules send DNS through their group. Subscription rules cannot enable Mac DNS.")
                    .font(.caption).foregroundColor(.secondary)
                if edits.privacy.dns {
                    HStack {
                        Picker("Default DNS proxy", selection: $edits.privacy.proxy) {
                            Text("Automatic").tag("")
                            if !edits.privacy.proxy.isEmpty && !targets.contains(edits.privacy.proxy) {
                                Text(verbatim: edits.privacy.proxy).tag(edits.privacy.proxy)
                            }
                            ForEach(targets, id: \.self) { Text(verbatim: $0).tag($0) }
                        }.frame(maxWidth: 340)
                        if let target = preview?.dnsTarget, edits.privacy.proxy.isEmpty {
                            Text(verbatim: "→ " + target).lineLimit(1)
                        }
                    }
                    if preview?.dnsTarget == "REJECT" {
                        Text("No proxy found. Other upstream queries will be refused.").foregroundColor(.orange)
                    } else {
                        Text("Use a proxy IP or static hosts entry. Without an upstream, queries use Cloudflare DoH via proxy. No direct fallback.")
                            .foregroundColor(.secondary)
                    }
                }
                Divider()
                Toggle("WebRTC leak protection", isOn: $edits.privacy.webRTC)
                    .toggleStyle(.switch).font(.headline)
                Text("Block all direct UDP, including QUIC, and direct TCP on common STUN and TURN ports. Calls may fail if the proxy lacks UDP.")
                    .foregroundColor(.secondary)
                Divider()
                Text("Changing protection switches reconnects this VM. Manage browser IP candidates and custom HTTPS resolvers in the browser.")
                    .foregroundColor(.secondary)
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private func snippet(_ text: Binding<String>, sample: String) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Leave blank to inherit this section.").foregroundColor(.secondary)
                Spacer()
                Button("Insert Example") { text.wrappedValue = sample }.disabled(!text.wrappedValue.isEmpty)
            }
            code(text)
        }
    }

    private func code(_ text: Binding<String>) -> some View {
        TextEditor(text: text).font(.system(.body, design: .monospaced)).padding(6)
            .background(Color(nsColor: .textBackgroundColor)).cornerRadius(6)
    }

    private func check() async {
        let draft = edits
        let id = manager.vmID
        let ok = await manager.perform {
            let result = try await UTMFlClashNetwork.background {
                let origin = try draft.source(for: source, vmID: id)
                let result = try draft.compose(UTMFlClashNetwork.readProfile(source, allowRemote: origin.allowRemote))
                if !origin.allowRemote { try UTMFlClashNetwork.checkLocal(Data(result.text.utf8)) }
                return result
            }
            preview = result
            targets = result.targets
            directDomains = result.directDomains
        }
        message = ok ? nil : manager.error
    }

    private func save() {
        Task {
            let saved = await manager.perform {
                try await manager.saveOverrides(edits, source: source, reset: reset)
            }
            if saved {
                if reset { selection?.wrappedValue.flClashSelections = [:] }
                dismiss()
            } else {
                message = manager.error
            }
        }
    }
}

private func targetMenu(_ selection: Binding<String>, names: [String]) -> some View {
    Menu {
        ForEach(names, id: \.self) { name in Button(name) { selection.wrappedValue = name } }
    } label: { Image(systemName: "chevron.down.circle") }.menuStyle(.borderlessButton).fixedSize().disabled(names.isEmpty)
}

private struct VMFlClashRuleEditor: View {
    let original: String?
    let targets: [String]
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind = "IP-CIDR"
    @State private var value = ""
    @State private var target = "DIRECT"
    @State private var noResolve = true
    @State private var raw = ""
    @State private var advanced = false

    private var line: String? {
        if advanced {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return try? UTMFlClashOverrides.rule(kind: kind, value: value, target: target, noResolve: noResolve)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Edit raw rule", isOn: $advanced)
            if advanced {
                TextField("Rule", text: $raw)
            } else {
                Form {
                    Picker("Type", selection: $kind) {
                        ForEach(["IP-CIDR", "IP-CIDR6", "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DST-PORT", "SRC-PORT", "NETWORK", "RULE-SET", "GEOIP", "GEOSITE"], id: \.self) { Text(verbatim: $0) }
                    }
                    TextField("IP, network or match value", text: $value)
                    HStack {
                        TextField("Target", text: $target)
                        targetMenu($target, names: ["DIRECT", "REJECT"] + targets)
                    }
                    if kind.hasPrefix("IP-CIDR") { Toggle("no-resolve", isOn: $noResolve) }
                }
                Text(verbatim: line ?? " ").font(.system(.caption, design: .monospaced)).foregroundColor(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") { if let line = line { save(line); dismiss() } }.disabled(line == nil).keyboardShortcut(.defaultAction)
            }
        }.frame(width: 420).padding(20)
        .onAppear { if let original = original { raw = original; advanced = true } }
    }
}

private struct VMFlClashProxyEditor: View {
    let group: Bool
    let targets: [String]
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var kind = ""
    @State private var server = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var members = ""

    private var line: String? {
        guard !name.isEmpty else { return nil }
        var entry: [String: Any] = ["name": name, "type": kind]
        if group {
            let nodes = members.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !nodes.isEmpty else { return nil }
            entry["proxies"] = nodes
        } else {
            guard !server.isEmpty, let port = UInt16(port), port > 0 else { return nil }
            entry["server"] = server
            entry["port"] = port
            if !username.isEmpty { entry["username"] = username }
            if !password.isEmpty { entry["password"] = password }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                TextField("Name", text: $name)
                Picker("Type", selection: $kind) {
                    ForEach(group ? ["select", "url-test", "fallback", "load-balance", "smart"] : ["socks5", "http", "trojan"], id: \.self) { Text(verbatim: $0) }
                }
                if group {
                    HStack {
                        TextField("Members separated by commas", text: $members)
                        Menu {
                            ForEach(["DIRECT", "REJECT"] + targets, id: \.self) { node in
                                Button(node) { members += (members.isEmpty ? "" : ", ") + node }
                            }
                        } label: { Image(systemName: "plus.circle") }.menuStyle(.borderlessButton).fixedSize()
                    }
                } else {
                    TextField("Server", text: $server)
                    TextField("Port", text: $port)
                    if kind != "trojan" { TextField("Username", text: $username) }
                    SecureField("Password", text: $password)
                }
            }
            Text("Edit the resulting YAML for more protocols and options.").foregroundColor(.secondary).font(.caption)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { if let line = line { save(line); dismiss() } }.disabled(line == nil).keyboardShortcut(.defaultAction)
            }
        }.frame(width: 410).padding(20).onAppear { kind = group ? "select" : "socks5" }
    }
}

@MainActor
struct VMFlClashHostDNSView: View {
    @Binding var privacy: UTMFlClashProtection
    let suggestions: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var draft = UTMFlClashProtection()
    @State private var invalid = false

    private var remaining: [String] {
        let entries = Set(draft.hostDomainEntries.map { $0.lowercased() })
        return suggestions.filter { !entries.contains($0.lowercased()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Intranet DNS Whitelist", systemImage: "network").font(.headline)
            Text("One domain per line. example.com includes subdomains. Use =app.example.com for one exact name.")
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft.hostDomainList)
                .font(.system(.body, design: .monospaced))
                .disableAutocorrection(true)
                .padding(6).background(Color(nsColor: .textBackgroundColor)).cornerRadius(6)
            HStack {
                Text("From DIRECT rules").fontWeight(.medium)
                Spacer()
                Button("Add All") { draft.addHostDomains(remaining) }.disabled(remaining.isEmpty)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    if remaining.isEmpty {
                        Text("No more explicit DIRECT domains to add.").foregroundColor(.secondary)
                    }
                    ForEach(remaining, id: \.self) { item in
                        HStack {
                            Text(verbatim: item).lineLimit(1)
                            Spacer()
                            Button("Add") { draft.addHostDomains([item]) }.buttonStyle(.borderless)
                        }.padding(.horizontal, 6)
                    }
                }
            }.frame(height: 82)
            Text("Only DNS uses the Mac’s default network. Connection rules stay unchanged. Choose Done, then Apply to reconnect this VM. Subscription updates never add entries.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Clear") { draft.hostDomainList = "" }.disabled(draft.hostDomainList.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") {
                    guard draft.validHostDomains else { invalid = true; return }
                    privacy.hostDomainList = draft.hostDomainList
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 530, height: 398)
        .onAppear { draft = privacy }
        .alert("Invalid DNS whitelist", isPresented: $invalid) {
            Button("OK") {}
        } message: {
            Text("Enter domain names without a URL, IP address or port. Prefix an exact hostname with =.")
        }
    }
}
