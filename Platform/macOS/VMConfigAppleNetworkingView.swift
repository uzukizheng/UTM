//
// Copyright © 2021 osy. All rights reserved.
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
import Virtualization
import UniformTypeIdentifiers

struct VMConfigAppleNetworkingView: View {
    @Binding var config: UTMAppleConfigurationNetwork
    @EnvironmentObject private var data: UTMData
    @State private var newMacAddress: String?
    var vmName: String = ""
    var vmID: UUID = UUID()
    var body: some View {
        Form {
            if let modeDescription = modeDescription {
                DetailedSection("", description: modeDescription) {
                    VMConfigConstantPicker("Network Mode", selection: $config.mode)
                }
            } else {
                VMConfigConstantPicker("Network Mode", selection: $config.mode)
            }
            HStack {
                TextField("MAC Address", text: $newMacAddress.bound, onCommit: {
                    commitMacAddress()
                })
                .onAppear {
                    newMacAddress = config.macAddress
                }
                Button("Random") {
                    let random = VZMACAddress.randomLocallyAdministered().string
                    newMacAddress = random
                    commitMacAddress()
                }
            }
            if config.mode == .flClash {
                VMFlClashNetworkSection(config: $config.flClashSettings, vmName: vmName, vmID: vmID)
            }
            if config.mode == .bridged {
                Section(header: Text("Bridged Settings")) {
                    Picker("Interface", selection: $config.bridgeInterface) {
                        Text("Automatic")
                            .tag(nil as String?)
                        ForEach(VZBridgedNetworkInterface.networkInterfaces, id: \.identifier) { interface in
                            Text(interface.localizedDisplayName.map { "\($0) (\(interface.identifier))" } ?? interface.identifier)
                                .tag(interface.identifier as String?)
                        }
                    }
                }
            }
        }
    }
    
    private var modeDescription: LocalizedStringKey? {
        switch config.mode {
        case .flClash: return "Traffic follows this virtual machine’s FlClash rules. Unmatched traffic is blocked. Other adapters and USB passthrough are disabled."
        case .natNetwork: return "Virtual machines using this mode in the same UTM app can connect to each other and access the internet through your Mac."
        case .host: return "Virtual machines using this mode in the same UTM app can connect to each other and your Mac. This network does not provide internet access."
        default: return nil
        }
    }
    
    private func commitMacAddress() {
        guard let macAddress = newMacAddress else {
            return
        }
        if let _ = VZMACAddress(string: macAddress) {
            config.macAddress = macAddress
        } else {
            data.busyWork {
                throw NSLocalizedString("Invalid MAC address.", comment: "VMConfigAppleNetworkingView")
            }
        }
    }
}

struct VMConfigAppleNetworkingView_Previews: PreviewProvider {
    @State static private var config = UTMAppleConfigurationNetwork()
    
    static var previews: some View {
        VMConfigAppleNetworkingView(config: $config)
    }
}

@MainActor
struct VMFlClashNetworkSection: View {
    @Binding var config: UTMFlClashSettings
    let vmName: String
    let vmID: UUID
    @EnvironmentObject private var data: UTMData
    @State private var isManagingSubscriptions = false
    @State private var subscriptionName: String?
    @State private var isChoosingProfile = false
    @State private var isEditingOverrides = false
    @State private var isChoosingNodes = false
    @State private var subnetPreview: UTMFlClashSubnet?
    @State private var subnetError: String?

    private var subnetSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("IPv4 Subnet", selection: Binding(get: { config.ipv4Subnet == nil }, set: { automatic in
                    config.ipv4Subnet = automatic ? nil : subnetPreview?.cidr ?? "192.168.127.0/30"
                })) {
                    Text("Automatic").tag(true)
                    Text("Specify Manually").tag(false)
                }
                if config.ipv4Subnet != nil {
                    TextField("IPv4 Subnet", text: Binding(get: { config.ipv4Subnet ?? "" }, set: { config.ipv4Subnet = $0 }),
                              prompt: Text(verbatim: "192.168.126.0/30"))
                        .labelsHidden()
                        .frame(width: 176)
                }
            }
            if let subnetError {
                Text(verbatim: subnetError).font(.caption).foregroundColor(.red)
            } else if let subnet = subnetPreview {
                Text("Guest \(subnet.guest) · Gateway and DNS \(subnet.gateway) · \(subnet.cidr)")
                    .font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            Text("Checked at startup. Use DHCP in the guest. Each VM has a separate network.")
                .font(.caption).foregroundColor(.secondary)
        }
        .task(id: config.ipv4Subnet) {
            let manual = config.ipv4Subnet
            subnetPreview = nil
            subnetError = nil
            do {
                if let manual {
                    _ = try UTMFlClashSubnet.parse(manual)
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                let candidate = try await UTMFlClashNetwork.background { try UTMFlClashSubnet.resolve(manual) }
                if !Task.isCancelled { subnetPreview = candidate }
            } catch {
                if !Task.isCancelled { subnetError = error.localizedDescription }
            }
        }
    }

    var body: some View {
        Section(header: Text("FlClash")) {
            subnetSettings
            HStack {
                if let url = config.flClashProfileURL {
                    if UTMFlClashSubscription.isManaged(url) {
                        Label(subscriptionName ?? NSLocalizedString("Subscription", comment: "FlClash"), systemImage: "arrow.triangle.2.circlepath")
                            .lineLimit(1)
                            .task(id: url) {
                                subscriptionName = try? await UTMFlClashNetwork.background { try UTMFlClashSubscription.read(url).subscription.name }
                            }
                    } else {
                        Text(verbatim: url.lastPathComponent).lineLimit(1).help(url.path)
                    }
                } else {
                    Text("No profile selected").foregroundColor(.secondary)
                }
                Spacer()
                Button("Profiles…") { isManagingSubscriptions = true }
                    .sheet(isPresented: $isManagingSubscriptions) {
                        VMFlClashSubscriptionSheet(vmID: vmID, selection: $config, vmName: vmName)
                    }
                Button("Choose YAML…") {
                    isChoosingProfile = true
                }
            }
            .fileImporter(isPresented: $isChoosingProfile, allowedContentTypes: [.yaml]) { result in
                do {
                    let url = try result.get()
                    config.setFlClashProfile(try UTMRegistryEntry.File(url: url, isReadOnly: true).url)
                } catch {
                    data.showErrorAlert(message: error.localizedDescription)
                }
            }
            if let profile = config.flClashProfileURL {
                HStack {
                    if config.flClashSelections.isEmpty {
                        Text("Profile defaults").foregroundColor(.secondary)
                    } else {
                        let summary = config.flClashSelections.keys.sorted().compactMap { group in
                            config.flClashSelections[group].map { "\(group) → \($0)" }
                        }.joined(separator: "  ·  ")
                        Text(verbatim: summary).lineLimit(1).help(summary)
                    }
                    Spacer()
                    Button("VM Overrides…") { isEditingOverrides = true }
                        .sheet(isPresented: $isEditingOverrides) {
                            VMFlClashOverridesView(manager: UTMFlClashProfiles(vmID: vmID), source: profile, selection: $config)
                        }
                    Button("Choose Nodes…") { isChoosingNodes = true }
                }
                .sheet(isPresented: $isChoosingNodes) {
                    VMFlClashNodesView(source: .settings($config, vmID), vmName: vmName) {
                        isChoosingNodes = false
                    }
                }
            }
        }
    }
}
