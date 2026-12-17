// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct UTMFlClashEvent: Decodable, Identifiable, Sendable {
    let id: UInt64
    let kind: String?
    let label: String
    let detail: String
    let time: TimeInterval?
}

struct UTMFlClashStats: Decodable, Sendable {
    struct Sample: Decodable, Sendable {
        let time: TimeInterval
        let upload: Int64
        let download: Int64
    }

    let history: [Sample]
    let upload: Int64
    let download: Int64
    let proxyUpload: Int64
    let proxyDownload: Int64
    let active: Int

    var rates: [Sample] {
        zip(history, history.dropFirst()).map { first, next in
            let elapsed = max(1, Int64(next.time - first.time))
            return Sample(time: next.time, upload: max(0, next.upload - first.upload) / elapsed,
                          download: max(0, next.download - first.download) / elapsed)
        }
    }
}

@MainActor
struct VMFlClashMonitorView: View {
    enum Page: String { case stats, request, dns, log, rules, providers, tools }
    let vm: any UTMFlClashMachine
    @State var page = Page.stats
    @State private var search = ""
    @State private var paused = false
    @State private var operation = false
    @State private var errorMessage: String?
    @State private var stats: UTMFlClashStats?
    @State private var rows: [UTMFlClashEvent] = []
    @State private var lookup = ""
    @State private var kind = "A"
    @State private var answer = ""
    @State private var confirmReset = false
    @State private var target = ""
    @State private var proxy = ""
    @State private var port = "443"
    @State private var report = ""
    @State private var groupNames: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $page) {
                Text("Traffic").tag(Page.stats)
                Text("Requests").tag(Page.request)
                Text("DNS").tag(Page.dns)
                Text("Logs").tag(Page.log)
                Text("Rule Hits").tag(Page.rules)
                Text("Providers").tag(Page.providers)
                Text("Tools").tag(Page.tools)
            }.labelsHidden().pickerStyle(.segmented).disabled(operation)
            if page == .tools {
                tools
            } else if page == .stats {
                if let stats = stats { dashboard(stats) } else { Spacer() }
            } else {
                if page == .dns { dnsTools }
                HStack {
                    TextField("Filter", text: $search).textFieldStyle(.roundedBorder)
                    if operation { ProgressView().controlSize(.small) }
                    Button(paused ? "Resume" : "Pause") { paused.toggle() }
                    if page != .rules && page != .providers {
                        Button("Clear History…") { confirmReset = true }
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows.filter { search.isEmpty || ($0.label + " " + $0.detail).localizedCaseInsensitiveContains(search) }) { item in
                            row(item)
                            Divider()
                        }
                    }
                }
                if page != .rules && page != .providers {
                    Text("Last 1,000 events in this VM session. Pausing stops display updates only.").font(.caption).foregroundColor(.secondary)
                }
            }
            if let errorMessage = errorMessage { Text(verbatim: errorMessage).font(.caption).foregroundColor(.red) }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(page == .stats ? "Reset traffic counters?" : "Clear requests, DNS and logs?", isPresented: $confirmReset) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { run(page == .stats ? "reset" : "clear") }
        }
        .task(id: page) {
            rows = []
            search = ""
            errorMessage = nil
            paused = false
            if page == .tools {
                groupNames = (try? await vm.flClashGroups().map(\.name)) ?? []
                if !groupNames.contains(proxy) { proxy = "" }
                return
            }
            while !Task.isCancelled {
                if !paused && !operation { await refresh() }
                do { try await Task.sleep(nanoseconds: page == .rules ? 3_000_000_000 : 1_000_000_000) } catch { return }
            }
        }
    }

    private var tools: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                TextField("Domain or IP", text: $target)
                TextField("Port", text: $port).frame(width: 66)
                Button("Check TCP Route") { run("route", name: target, kind: port) }
                    .disabled(target.isEmpty || (UInt16(port) ?? 0) == 0)
            }
            Divider()
            HStack {
                Picker("Proxy", selection: $proxy) {
                    Text("Rule").tag("")
                    ForEach(groupNames, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                Button("Check Exit IP") { run("outbound", name: proxy) }
                Button("Test Services") { run("services", name: proxy) }
            }
            Text("Checks contact ipify or the services tested via this engine. Results describe the selected route, not every guest connection.")
                .font(.caption).foregroundColor(.secondary)
            HStack {
                if !vm.flClashProfiles.localOnly {
                    Menu("Update Geodata") {
                        ForEach(["MMDB", "ASN", "GEOSITE"], id: \.self) { kind in
                            Button(kind) { run("geo", name: kind) }
                        }
                    }.fixedSize()
                }
                if operation { ProgressView().controlSize(.small) }
            }
            ScrollView {
                Text(verbatim: report).textSelection(.enabled).font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.background(Color(nsColor: .textBackgroundColor)).cornerRadius(6)
        }.disabled(operation)
    }

    private var dnsTools: some View {
        VStack(alignment: .leading) {
            HStack {
                TextField("Domain", text: $lookup)
                Picker("", selection: $kind) {
                    ForEach(["A", "AAAA", "CNAME", "TXT", "MX", "NS", "HTTPS"], id: \.self) { Text(verbatim: $0) }
                }.frame(width: 93).labelsHidden()
                Button("Query") { run("lookup", name: lookup, kind: kind) }.disabled(lookup.isEmpty)
                Button("Flush DNS Cache") { run("flush") }
            }
            if !answer.isEmpty {
                ScrollView { Text(verbatim: answer).textSelection(.enabled).font(.caption).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 54)
            }
        }.disabled(operation)
    }

    private func row(_ item: UTMFlClashEvent) -> some View {
        HStack(alignment: .top) {
            if let time = item.time {
                Text(Date(timeIntervalSince1970: time), style: .time).monospacedDigit().foregroundColor(.secondary).frame(width: 82)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.label).fontWeight(.medium)
                Text(verbatim: item.detail).font(.caption).foregroundColor(.secondary)
            }.textSelection(.enabled)
            Spacer()
            if page == .providers {
                if item.kind == "Proxy" {
                    Button("Health Check") { run("health", name: item.label) }
                }
                if !vm.flClashProfiles.localOnly {
                    Button("Update") { run("update", name: item.label, kind: item.kind ?? "") }
                }
            }
        }.padding(.vertical, 8).padding(.horizontal, 4).disabled(operation)
    }

    private func run(_ action: String, name: String = "", kind: String = "") {
        guard !operation else { return }
        operation = true
        errorMessage = nil
        Task {
            defer { operation = false }
            do {
                if page == .tools {
                    report = ""
                    if action == "geo" {
                        let _: Bool = try await vm.inspectFlClash(action, name: name)
                        report = NSLocalizedString("Update started. Check Logs for the result.", comment: "FlClash")
                    } else {
                        report = try await vm.inspectFlClash(action, name: name, kind: kind)
                    }
                    return
                } else if action == "lookup" {
                    answer = ""
                    answer = try await vm.inspectFlClash(action, name: name, kind: kind)
                } else {
                    let _: Bool = try await vm.inspectFlClash(action, name: name, kind: kind)
                    if action == "clear" || action == "flush" { answer = "" }
                }
                await refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func refresh() async {
        let current = page
        do {
            if current == .stats {
                let result: UTMFlClashStats = try await vm.inspectFlClash(current.rawValue)
                if !Task.isCancelled { stats = result }
            } else {
                let result: [UTMFlClashEvent] = try await vm.inspectFlClash(current.rawValue)
                if !Task.isCancelled && current == page { rows = result }
            }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func dashboard(_ stats: UTMFlClashStats) -> some View {
        let rates = stats.rates
        let peak = max(1, rates.map { max($0.download, $0.upload) }.max() ?? 0)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                metric("Download", stats.download, stats.proxyDownload, rates.last?.download, .blue)
                metric("Upload", stats.upload, stats.proxyUpload, rates.last?.upload, .green)
            }
            HStack {
                Text("Traffic history")
                Spacer()
                Text(verbatim: bytes(peak) + "/s")
            }.foregroundColor(.secondary).font(.caption)
            Canvas { context, size in
                let duration = max(15, (rates.last?.time ?? 0) - (rates.first?.time ?? 0))
                for (key, color) in [(\UTMFlClashStats.Sample.download, Color.blue), (\UTMFlClashStats.Sample.upload, Color.green)] {
                    var path = Path()
                    for (index, point) in rates.enumerated() {
                        let x = size.width * (1 - CGFloat((rates.last?.time ?? point.time) - point.time) / CGFloat(duration))
                        let y = size.height * (1 - CGFloat(point[keyPath: key]) / CGFloat(peak))
                        if index == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    context.stroke(path, with: .color(color), lineWidth: 2)
                }
            }.padding(8).background(Color(nsColor: .textBackgroundColor)).cornerRadius(8)
            HStack {
                Text("Connections")
                Text(verbatim: String(stats.active)).monospacedDigit()
                Spacer()
                Button("Reset Traffic…") { confirmReset = true }
            }
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func metric(_ title: LocalizedStringKey, _ total: Int64, _ proxy: Int64, _ rate: Int64?, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(verbatim: bytes(rate ?? 0) + "/s").foregroundColor(color).monospacedDigit()
            }
            Text(verbatim: bytes(total)).font(.title2).monospacedDigit()
            HStack { Text("Proxied"); Text(verbatim: bytes(proxy)) }.font(.caption).foregroundColor(.secondary)
        }.padding(14).background(color.opacity(0.08)).cornerRadius(8)
    }
}
