// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct VMFlClashBackupView: View {
    @ObservedObject var manager: UTMFlClashProfiles
    let selection: Binding<UTMFlClashSettings>?
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var remote = false
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var importing = false
    @State private var exporting = false
    @State private var confirmUpload = false
    @State private var confirmRestore = false
    @State private var document: Archive?
    @State private var decoded: UTMFlClashBackup?
    @State private var completed = false
    @State private var message: String?

    private struct Archive: FileDocument {
        static let readableContentTypes: [UTType] = [.data]
        let bytes: Data
        init(bytes: Data) { self.bytes = bytes }
        init(configuration: ReadConfiguration) throws { throw UTMFlClashError.backup }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: bytes) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Backup and Restore").font(.headline)
            Text("Includes profiles, subscription links, selected nodes and VM overrides. Remember your backup password. It cannot be recovered.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("", selection: $remote) {
                Text("Local File").tag(false)
                Text("WebDAV").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            Form {
                SecureField("Backup password", text: $passphrase)
                if remote {
                    TextField("HTTPS file URL", text: $address)
                    TextField("Username", text: $user)
                    SecureField("WebDAV password", text: $password)
                }
            }
            if remote {
                Text("The Mac connects to this file directly. The server address and account are not saved.").font(.caption).foregroundColor(.secondary)
            }
            if let message = message { Text(verbatim: message).foregroundColor(.red) }
            if completed { Label("Backup saved", systemImage: "checkmark.circle").foregroundColor(.green) }
            HStack {
                if manager.working { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Group {
                    Button("Restore…") {
                        if remote { read(nil) } else { importing = true }
                    }
                    Button("Back Up…") {
                        if remote { confirmUpload = true } else { write() }
                    }
                }.disabled(passphrase.isEmpty || (remote && address.isEmpty))
            }
        }
        .padding(20).frame(width: 480).disabled(manager.working).interactiveDismissDisabled(manager.working)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result { read(url) }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .data, defaultFilename: "UTM-FlClash.utmfc") { result in
            if case .success = result { completed = true } else { message = UTMFlClashError.backup.localizedDescription }
            document = nil
        }
        .alert("Replace the WebDAV file?", isPresented: $confirmUpload) {
            Button("Cancel", role: .cancel) {}
            Button("Upload", role: .destructive) { write() }
        }
        .alert("Restore this VM’s FlClash settings?", isPresented: $confirmRestore) {
            Button("Cancel", role: .cancel) { decoded = nil }
            Button("Restore", role: .destructive) { restore() }
        } message: {
            Text("Only restore trusted backups. This imports new profile copies, replaces overrides, and may activate scripts, direct routing and automatic updates.")
        }
    }

    private func transfer(_ data: Data?) async throws -> Data {
        guard let url = URL(string: address) else { throw UTMFlClashError.webDAV }
        return try await UTMFlClashWebDAV().transfer(url: url, user: user, password: password, upload: data)
    }

    private func perform(_ body: @escaping () async throws -> Void) {
        completed = false
        message = nil
        Task {
            if !(await manager.perform(body)) { message = manager.error }
        }
    }

    private func write() {
        perform {
            let source = selection?.wrappedValue ?? manager.vm?.flClashSettings
            let id = manager.vmID
            let secret = passphrase
            let data = try await UTMFlClashNetwork.background {
                try UTMFlClashBackup.snapshot(vmID: id, url: source?.flClashProfileURL, picks: source?.flClashSelections ?? [:]).seal(password: secret)
            }
            if remote {
                _ = try await transfer(data)
                completed = true
            } else {
                document = Archive(bytes: data)
                exporting = true
            }
        }
    }

    private func read(_ url: URL?) {
        perform {
            let data: Data
            if let url = url {
                data = try await UTMFlClashNetwork.background {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard let size = size, size <= UTMFlClashBackup.limit else { throw UTMFlClashError.backup }
                    return try Data(contentsOf: url)
                }
            } else {
                data = try await transfer(nil)
            }
            let secret = passphrase
            decoded = try await UTMFlClashNetwork.background { try UTMFlClashBackup.open(data, password: secret) }
            confirmRestore = true
        }
    }

    private func restore() {
        guard let backup = decoded else { return }
        perform {
            if let active = try await manager.restore(backup) {
                selection?.wrappedValue.setFlClashProfile(active)
                selection?.wrappedValue.flClashSelections = backup.selections
            }
            decoded = nil
            dismiss()
        }
    }
}
