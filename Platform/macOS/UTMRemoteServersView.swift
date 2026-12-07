//
// Copyright © 2026 UTM contributors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import SwiftUI

private let kTimeoutSeconds: UInt64 = 60

/// Lists the Macs that run UTM Server, found on this network or saved, to connect to one: its virtual machines are
/// then listed after this Mac's own.
struct UTMRemoteServersView: View {
    @ObservedObject var remoteData: UTMRemoteData
    @ObservedObject private var remoteClientState: UTMRemoteClient.State
    @Environment(\.dismiss) private var dismiss
    @State private var selectedServer: UTMRemoteClient.State.SavedServer?
    @State private var isAutoConnect: Bool = false

    init(remoteData: UTMRemoteData) {
        self.remoteData = remoteData
        self.remoteClientState = remoteData.remoteClient.state
    }

    var body: some View {
        Group {
            if let server = selectedServer {
                UTMRemoteServerConnectView(remoteData: remoteData, remoteClientState: remoteClientState, server: server, isAutoConnect: isAutoConnect) { isConnected in
                    if isConnected {
                        dismiss()
                    } else {
                        selectedServer = nil
                    }
                }
            } else {
                serverList
            }
        }
        .frame(minWidth: 440, idealWidth: 440, minHeight: 420, idealHeight: 460)
        .alert(item: $remoteClientState.alertMessage) { item in
            Alert(title: Text(item.message))
        }
        .onAppear {
            Task {
                await remoteData.remoteClient.startScanning()
            }
        }
        .onDisappear {
            Task {
                await remoteData.remoteClient.stopScanning()
            }
        }
    }

    private var serverList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Select a UTM Server")
                    .font(.headline)
                Spacer()
                if remoteClientState.isScanning {
                    ProgressView()
                        .controlSize(.small)
                }
            }.padding()
            List {
                if !remoteClientState.savedServers.isEmpty {
                    Section {
                        ForEach(remoteClientState.savedServers) { server in
                            serverButton(server.displayName, model: server.model) {
                                isAutoConnect = true
                                selectedServer = server
                            }
                            .disabled(!server.isAvailable)
                            .contextMenu {
                                Button {
                                    isAutoConnect = false
                                    selectedServer = server
                                } label: {
                                    Label("Edit…", systemImage: "slider.horizontal.3")
                                }
                                DestructiveButton("Delete") {
                                    remoteClientState.delete(server: server)
                                    Task {
                                        await remoteData.remoteClient.refresh()
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("Saved")
                    }
                }
                Section {
                    ForEach(remoteClientState.foundServers) { server in
                        serverButton(server.name, model: server.model) {
                            isAutoConnect = true
                            selectedServer = UTMRemoteClient.State.SavedServer(from: server)
                        }
                    }
                } header: {
                    Text("Discovered")
                } footer: {
                    helpText
                }
            }
            Divider()
            HStack {
                Button {
                    isAutoConnect = false
                    selectedServer = .init()
                } label: {
                    Label("New Connection", systemImage: "plus")
                }
                Spacer()
                Button("Close") {
                    dismiss()
                }.keyboardShortcut(.cancelAction)
            }.padding()
        }
    }

    private func serverButton(_ name: String, model: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MacDeviceLabel(name, device: .init(model: model))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder
    private var helpText: some View {
        if remoteClientState.isLocalNetworkDenied {
            Text("Please allow this app to access your local network when prompted or in Settings.")
        } else if remoteClientState.foundServers.isEmpty {
            Text("Make sure the latest version of UTM is running on your Mac and UTM Server is enabled. You can download UTM from the Mac App Store.")
        }
    }
}

/// The settings of a connection to a Mac, which connects as it opens for a Mac picked from the list.
private struct UTMRemoteServerConnectView: View {
    @ObservedObject var remoteData: UTMRemoteData
    @ObservedObject var remoteClientState: UTMRemoteClient.State
    @State var server: UTMRemoteClient.State.SavedServer
    let isAutoConnect: Bool
    /// Called with whether the connection was made, when it is or when the user goes back to the list.
    let onDone: (Bool) -> Void

    @State private var connectionTask: Task<Void, Never>?
    @State private var isPasswordRequired: Bool = false
    @State private var isTrustButton: Bool = false

    private var isConnecting: Bool {
        connectionTask != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $server.name, prompt: Text("Name (optional)"))
                }
                Section {
                    if server.endpoint != nil {
                        Text(server.hostname)
                    } else {
                        TextField("Host", text: $server.hostname, prompt: Text("Hostname or IP address"))
                        TextField("Port", value: $server.port, format: .number.grouping(.never), prompt: Text("Port"))
                    }
                } header: {
                    Text("Host")
                }
                Section {
                    TextField("Relay address", text: $server.relayAddress.bound, prompt: Text("Relay address"))
                    SecureField("Relay token", text: $server.relayToken.bound, prompt: Text("Relay token"))
                    Toggle("Relay Only", isOn: $server.isRelayOnly)
                        .disabled(!server.isRelayed)
                    Button {
                        pastePairingLink()
                    } label: {
                        Label("Paste Pairing Link", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("Relay")
                } footer: {
                    Text("Used when the Mac is not found on this network or does not answer directly, and always with Relay Only. Copy the pairing link from the UTM Server window on the Mac.")
                }
                let fingerprint = (server.fingerprint ^ remoteData.remoteClient.fingerprint).hexString()
                if !fingerprint.isEmpty {
                    Section {
                        Text(fingerprint)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    } header: {
                        Text("Fingerprint")
                    }
                }
                if isPasswordRequired {
                    Section {
                        SecureField("Password", text: $server.password.bound)
                        Toggle("Save Password", isOn: $server.shouldSavePassword)
                    } header: {
                        Text("Password")
                    }
                }
            }
            .modifier(GroupedFormStyle())
            .disabled(isConnecting)
            Divider()
            HStack {
                if isConnecting {
                    ProgressView()
                        .controlSize(.small)
                    Text(server.isReachedThroughRelay ? "Connecting through the relay…" : "Connecting directly…")
                        .foregroundColor(.secondary)
                }
                Spacer()
                if isConnecting {
                    Button("Cancel") {
                        connectionTask?.cancel()
                    }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Cancel") {
                        onDone(false)
                    }.keyboardShortcut(.cancelAction)
                    Button {
                        connect()
                    } label: {
                        if isTrustButton {
                            Text("Trust")
                        } else {
                            Text("Connect")
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled((server.hostname.isEmpty && !server.isRelayed) || !server.isAvailable)
                }
            }.padding()
        }
        .onAppear {
            // if we have an existing password, assume it should be saved
            if server.password?.isEmpty == false {
                server.shouldSavePassword = true
            }
            if isAutoConnect {
                connect()
            }
        }
    }

    private func pastePairingLink() {
        guard let text = NSPasteboard.general.string(forType: .string), let pairing = UTMRemoteRelayPairing(link: text) else {
            remoteClientState.showErrorAlert(NSLocalizedString("The clipboard does not contain a UTM relay pairing link.", comment: "UTMRemoteServersView"))
            return
        }
        guard server.fingerprint.isEmpty || server.fingerprint == pairing.fingerprint else {
            remoteClientState.showErrorAlert(NSLocalizedString("This pairing link is for a different Mac.", comment: "UTMRemoteServersView"))
            return
        }
        server.apply(pairing)
    }

    private func connect() {
        guard connectionTask == nil else {
            return
        }
        connectionTask = Task { @MainActor in
            let timeoutTask = Task { @MainActor in
                try await Task.sleep(nanoseconds: kTimeoutSeconds * NSEC_PER_SEC)
                connectionTask?.cancel()
                remoteClientState.showErrorAlert(NSLocalizedString("Timed out trying to connect.", comment: "UTMRemoteServersView"))
            }
            let isConnected = await _connect()
            timeoutTask.cancel()
            connectionTask = nil
            if isConnected {
                onDone(true)
            }
        }
    }

    /// Connects, and lists the Mac's virtual machines. The list is one Mac's at a time, so a Mac connected
    /// to before is left first.
    private func _connect() async -> Bool {
        do {
            if remoteClientState.isConnected {
                await remoteData.disconnect().value
            }
            try await remoteData.remoteClient.connect(server)
            remoteData.serverName = server.displayName
            await remoteData.listRefresh()
            return true
        } catch {
            if case UTMRemoteClient.ConnectionError.passwordRequired = error {
                withAnimation {
                    isPasswordRequired = true
                    isTrustButton = false
                }
            } else if case UTMRemoteClient.ConnectionError.fingerprintUntrusted(let fingerprint) = error, server.fingerprint.isEmpty {
                withAnimation {
                    server.fingerprint = fingerprint
                    isTrustButton = true
                }
                remoteClientState.showErrorAlert(error.localizedDescription)
            } else if error is CancellationError {
                // ignore it
            } else {
                remoteClientState.showErrorAlert(error.localizedDescription)
            }
            return false
        }
    }
}

/// A form in grouped sections where the system has them.
private struct GroupedFormStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 13, *) {
            content.formStyle(.grouped)
        } else {
            content.padding()
        }
    }
}

/// The virtual machines of the Mac this one is connected to, under that Mac's name, after this Mac's own in the list.
struct UTMRemoteSidebarSection: View {
    @ObservedObject var remoteData: UTMRemoteData
    @ObservedObject private var remoteClientState: UTMRemoteClient.State

    init(remoteData: UTMRemoteData) {
        self.remoteData = remoteData
        self.remoteClientState = remoteData.remoteClient.state
    }

    var body: some View {
        if remoteClientState.isConnected {
            Section {
                // the IDs are the other Mac's, which can be this Mac's own, as when it is connected to itself
                ForEach(remoteData.virtualMachines, id: \.remoteRowID) { vm in
                    UTMRemoteVMRow(vm: vm)
                }.onMove { fromOffsets, toOffset in
                    remoteData.listMove(fromOffsets: fromOffsets, toOffset: toOffset)
                }
            } header: {
                HStack {
                    Text(remoteData.serverName)
                    if remoteData.remoteActivity != nil {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Spacer()
                    Button {
                        remoteData.disconnect()
                    } label: {
                        Label("Disconnect", systemImage: "eject")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Disconnect from this Mac. Its virtual machines keep running.")
                }
            }
            // what is done to these virtual machines is done on the other Mac
            .environmentObject(remoteData as UTMData)
        } else {
            UTMRemoteConnectRow()
        }
    }
}

/// A virtual machine of the other Mac: listed as this Mac's own are once loaded, and as unavailable or loading until
/// then. It watches the virtual machine, as loading it does not change the list.
private struct UTMRemoteVMRow: View {
    @ObservedObject var vm: VMData

    var body: some View {
        if vm.isLoaded {
            VMCardView(vm: vm)
                .modifier(VMContextMenuModifier(vm: vm))
                .tag(vm)
        } else {
            UTMUnavailableVMView(vm: vm)
        }
    }
}

private extension VMData {
    /// Tells a virtual machine of the other Mac apart from one of this Mac with the same ID.
    var remoteRowID: String {
        "remote-" + id.uuidString
    }
}

/// Offers to connect to UTM on another Mac, at the end of the list while connected to none.
struct UTMRemoteConnectRow: View {
    var body: some View {
        Button {
            NotificationCenter.default.post(name: NSNotification.ConnectToServer, object: nil)
        } label: {
            Label("Connect to Server…", systemImage: "server.rack")
        }
        .buttonStyle(.borderless)
        .help("Connect to UTM on another Mac")
        .padding([.top, .bottom], 6)
    }
}

private extension UTMRemoteClient.State.SavedServer {
    var displayName: String {
        if !name.isEmpty {
            return name
        } else if !hostname.isEmpty {
            return hostname
        } else {
            return relayAddress ?? ""
        }
    }
}
