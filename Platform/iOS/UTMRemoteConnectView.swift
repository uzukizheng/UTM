//
// Copyright © 2023 osy. All rights reserved.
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

struct UTMRemoteConnectView: View {
    @ObservedObject var remoteClientState: UTMRemoteClient.State
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var data: UTMRemoteData
    @State private var selectedServer: UTMRemoteClient.State.SavedServer?
    @State private var isAutoConnect: Bool = false

    private var remoteClient: UTMRemoteClient {
        data.remoteClient
    }

    var body: some View {
        VStack {
            HStack {
                if remoteClientState.isScanning {
                    ProgressView().progressViewStyle(.circular)
                }
                Spacer()
                Text("Select a UTM Server")
                    .font(.headline)
                Spacer()
                Button {
                    openURL(URL(string: "https://docs.getutm.app/remote/")!)
                } label: {
                    Label("Help", systemImage: "questionmark.circle")
                        .labelStyle(.iconOnly)
                        .font(.title2)
                }
                Button {
                    selectedServer = .init()
                } label: {
                    Label("New Connection", systemImage: "plus")
                        .labelStyle(.iconOnly)
                        .font(.title2)
                }
            }.padding()
            List {
                if remoteClientState.savedServers.count > 0 {
                    Section(header: Text("Saved")) {
                        ForEach(remoteClientState.savedServers) { server in
                            Button {
                                isAutoConnect = true
                                selectedServer = server
                            } label: {
                                MacDeviceLabel(server.displayName, device: .init(model: server.model))
                            }.disabled(!server.isAvailable)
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
                                        await remoteClient.refresh()
                                    }
                                }
                            }
                        }.onDelete { indexSet in
                            remoteClientState.savedServers.remove(atOffsets: indexSet)
                            Task {
                                await remoteClient.refresh()
                            }
                        }
                    }
                }
                Section(header: Text("Discovered"), footer: helpText) {
                    ForEach(remoteClientState.foundServers) { server in
                        Button {
                            isAutoConnect = true
                            selectedServer = UTMRemoteClient.State.SavedServer(from: server)
                        } label: {
                            MacDeviceLabel(server.name, device: .init(model: server.model))
                        }
                    }
                }
            }.listStyle(.insetGrouped)
        }.alert(item: $remoteClientState.alertMessage) { item in
            item.alert
        }
        .overlay(alignment: .bottom) {
            if let toast = remoteClientState.toastMessage {
                Text(toast.message)
                    .font(.callout)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 32)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: toast.id) {
                        try? await Task.sleep(nanoseconds: 3 * NSEC_PER_SEC)
                        if !Task.isCancelled && remoteClientState.toastMessage?.id == toast.id {
                            remoteClientState.toastMessage = nil
                        }
                    }
            }
        }
        .animation(.easeInOut, value: remoteClientState.toastMessage)
        .sheet(item: $selectedServer) { server in
            ServerConnectView(remoteClientState: remoteClientState, server: server, isAutoConnect: $isAutoConnect)
        }
        .onAppear {
            Task {
                await remoteClient.startScanning()
            }
        }
        .onDisappear {
            Task {
                await remoteClient.stopScanning()
            }
        }
        .onChange(of: scenePhase) { newValue in
            if newValue == .active {
                Task {
                    await remoteClient.resumeScanning()
                }
            }
        }
    }

    @ViewBuilder
    private var helpText: some View {
        if remoteClientState.isLocalNetworkDenied {
            VStack(alignment: .leading) {
                Text("Please allow this app to access your local network when prompted or in Settings.")
                Button("Open Settings") {
                    UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                }
            }
        } else if remoteClientState.foundServers.isEmpty {
            Text("Make sure the latest version of UTM is running on your Mac and UTM Server is enabled. You can download UTM from the Mac App Store.")
        }
    }
}

private struct ServerConnectView: View {
    @ObservedObject var remoteClientState: UTMRemoteClient.State
    @State var server: UTMRemoteClient.State.SavedServer
    @Binding var isAutoConnect: Bool

    @EnvironmentObject private var data: UTMRemoteData
    @Environment(\.presentationMode) private var presentationMode: Binding<PresentationMode>

    @State private var connectionTask: Task<Void, Error>?
    private var isConnecting: Bool {
        connectionTask != nil
    }
    @State private var isPasswordRequired: Bool = false
    @State private var isTrustButton: Bool = false

    private var remoteClient: UTMRemoteClient {
        data.remoteClient
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("", text: $server.name, prompt: Text("Name (optional)"))
                } header: {
                    Text("Name")
                }
                Section {
                    if server.endpoint != nil {
                        Text(server.hostname)
                    } else {
                        TextField("", text: $server.hostname, prompt: Text("Hostname or IP address"))
                            .keyboardType(.asciiCapable)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField("", value: $server.port, format: .number.grouping(.never), prompt: Text("Port"))
                            .keyboardType(.decimalPad)
                    }
                } header: {
                    Text("Host")
                }
                Section {
                    TextField("", text: $server.relayAddress.bound, prompt: Text("Relay address"))
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("", text: $server.relayToken.bound, prompt: Text("Relay token"))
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
                let fingerprint = (server.fingerprint ^ remoteClient.fingerprint).hexString()
                if !fingerprint.isEmpty {
                    Section {
                        if #available(iOS 16.4, *) {
                            Text(fingerprint).monospaced()
                        } else {
                            Text(fingerprint)
                        }
                    } header: {
                        Text("Fingerprint")
                    }
                }
                if isPasswordRequired {
                    Section {
                        FocusedPasswordView(password: $server.password.bound)
                        Toggle("Save Password", isOn: $server.shouldSavePassword)
                    } header: {
                        Text("Password")
                    }
                }
            }.disabled(isConnecting)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Text("Close")
                    }.disabled(isConnecting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        if isConnecting {
                            ProgressView().progressViewStyle(.circular)
                            Button {
                                connectionTask?.cancel()
                            } label: {
                                Text("Cancel")
                            }
                        } else {
                            Button {
                                connect()
                            } label: {
                                if isTrustButton {
                                    Text("Trust")
                                } else {
                                    Text("Connect")
                                }
                            }.disabled((server.hostname.isEmpty && !server.isRelayed) || !server.isAvailable)
                        }
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if isConnecting {
                Text(server.isReachedThroughRelay ? "Connecting through the relay…" : "Connecting directly…")
                    .font(.callout)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 32)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut, value: isConnecting)
        .onAppear {
            // if we have an existing password, assume it should be saved
            if server.password?.isEmpty == false {
                server.shouldSavePassword = true
            }
            if isAutoConnect {
                connect()
            }
        }
        .alert(item: $remoteClientState.alertMessage) { item in
            item.alert
        }
    }

    private func pastePairingLink() {
        guard let text = UIPasteboard.general.string, let pairing = UTMRemoteRelayPairing(link: text) else {
            remoteClientState.showErrorAlert(NSLocalizedString("The clipboard does not contain a UTM relay pairing link.", comment: "UTMRemoteConnectView"))
            return
        }
        guard server.fingerprint.isEmpty || server.fingerprint == pairing.fingerprint else {
            remoteClientState.showErrorAlert(NSLocalizedString("This pairing link is for a different Mac.", comment: "UTMRemoteConnectView"))
            return
        }
        server.apply(pairing)
    }

    private func connect() {
        guard connectionTask == nil else {
            return
        }
        connectionTask = Task {
            let timeoutTask = Task {
                try await Task.sleep(nanoseconds: kTimeoutSeconds * NSEC_PER_SEC)
                connectionTask?.cancel()
                remoteClientState.showErrorAlert(NSLocalizedString("Timed out trying to connect.", comment: "UTMRemoteConnectView"))
            }
            await _connect()
            timeoutTask.cancel()
            connectionTask = nil
        }
    }

    private func _connect() async {
        do {
            try await remoteClient.connect(server)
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
        }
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

private struct FocusedPasswordView: View {
    @Binding var password: String

    @FocusState private var isFocused: Bool

    var body: some View {
        SecureField("Password", text: $password)
            .focused($isFocused)
            .onAppear {
                isFocused = true
            }
    }
}

private extension UTMRemoteClient.State.AlertMessage {
    /// The alert for this message, with a way to Settings when the problem can only be fixed there.
    var alert: Alert {
        guard isSettingsOffered else {
            return Alert(title: Text(message))
        }
        return Alert(title: Text(message), primaryButton: .default(Text("Open Settings")) {
            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
        }, secondaryButton: .cancel())
    }
}

#Preview {
    UTMRemoteConnectView(remoteClientState: .init())
}
