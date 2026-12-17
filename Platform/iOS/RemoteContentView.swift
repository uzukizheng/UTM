//
// Copyright © 2024 osy. All rights reserved.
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

struct RemoteContentView: View {
    @ObservedObject var remoteClientState: UTMRemoteClient.State
    @EnvironmentObject private var data: UTMRemoteData

    var body: some View {
        Group {
            if remoteClientState.isConnected {
                if let display = data.appleDisplay {
                    UTMRemoteAppleDisplayView(display: display, onReconnect: {
                        data.reconnectAppleDisplay()
                    }, onClose: {
                        data.appleDisplay = nil
                    })
                } else {
                    ContentView()
                        .environmentObject(data as UTMData)
                        .overlay(alignment: .bottom) {
                            // outside the list, which is disabled while it waits
                            RemoteActivityNote(activity: data.remoteActivity, onSwitchServer: {
                                data.disconnect()
                            })
                        }
                }
            } else {
                UTMRemoteConnectView(remoteClientState: remoteClientState)
                    .transition(.move(edge: .leading))
            }
        }
        .onChange(of: remoteClientState.isConnected) { isConnected in
            if isConnected {
                // an alert left from the connection before, as when it failed, is old news
                data.alertItem = nil
            } else {
                data.appleDisplay = nil
            }
        }
    }
}

#if os(iOS)
/// Both panes stay in the library hierarchy, including at compact widths.
struct RemoteLibraryView: View {
    @EnvironmentObject private var data: UTMData
    @State private var editMode: EditMode = .inactive

    private var selection: VMData? {
        data.virtualMachines.first { $0.id == data.selectedVM?.id } ?? data.virtualMachines.first
    }

    var body: some View {
        GeometryReader { geometry in
            let selected = selection
            let sidebarWidth = min(260, geometry.size.width * 0.35)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Virtual Machines")
                            .font(.headline)
                        Spacer(minLength: 0)
                        Button {
                            editMode = editMode.isEditing ? .inactive : .active
                        } label: {
                            Label(editMode.isEditing ? "Done" : "Edit",
                                  systemImage: editMode.isEditing ? "checkmark" : "pencil")
                                .labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 14)
                    machineList(compact: sidebarWidth < 165)
                    Divider()
                    Button {
                        (data as? UTMRemoteData)?.disconnect()
                    } label: {
                        Label("Switch Server", systemImage: "server.rack")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 12)
                    }
                    .buttonStyle(.plain)
                }
                .frame(width: sidebarWidth)
                .background(Color(uiColor: .secondarySystemBackground))
                Divider()
                if let vm = selected {
                    RemoteLibraryDetail(vm: vm)
                        // a list refresh makes new objects for the same machines: keep the controls,
                        // and a display they are opening, on screen
                        .id(vm.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Text("No virtual machines found.")
                                .foregroundStyle(.secondary)
                            RemoteLibraryHelpLinks()
                        }
                        .padding()
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .sheet(isPresented: $data.showNewVMSheet) { VMWizardView() }
        .onReceive(NSNotification.OpenVirtualMachine) { _ in data.showNewVMSheet = false }
        .onAppear(perform: synchronizeSelection)
        .onChange(of: data.virtualMachines.map(ObjectIdentifier.init)) { _ in
            synchronizeSelection()
        }
    }

    @ViewBuilder private func machineList(compact: Bool) -> some View {
        let selectedID = selection?.id
        let list = List {
            ForEach(data.virtualMachines) { vm in
                RemoteLibraryRow(vm: vm, isSelected: vm.id == selectedID, compact: compact) {
                    data.selectedVM = vm
                }
            }
            .onMove(perform: data.listMove)
        }
        .listStyle(.plain)
        .environment(\.editMode, $editMode)
        if #available(iOS 16, *) {
            list.scrollContentBackground(.hidden)
        } else {
            list
        }
    }

    private func synchronizeSelection() {
        let current = selection
        if data.selectedVM !== current {
            data.selectedVM = current
        }
    }
}

private struct RemoteLibraryRow: View {
    @ObservedObject var vm: VMData
    let isSelected: Bool
    let compact: Bool
    let select: () -> Void

    var body: some View {
        Group {
            if vm.isLoaded {
                selectionButton.modifier(VMContextMenuModifier(vm: vm))
            } else {
                selectionButton
            }
        }
        .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private var selectionButton: some View {
        Button(action: select) {
            HStack(spacing: 7) {
                if !compact {
                    Image(systemName: "desktopcomputer")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.detailsTitleLabel)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if compact {
                            Image(systemName: "desktopcomputer").accessibilityHidden(true)
                        }
                        Text((vm as? VMRemoteData)?.remoteStateDescription ?? vm.detailsSubtitleLabel)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Color.primary.opacity(0.09) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct RemoteLibraryDetail: View {
    @ObservedObject var vm: VMData
    @State private var showingFlClash = false

    private var flClashServer: UTMRemoteClient.Remote? {
        if let spice = vm.wrapped as? UTMRemoteSpiceVirtualMachine,
           spice.config.networks.contains(where: { $0.mode == .flClash }) {
            return spice.server
        }
        return nil
    }

    var body: some View {
        if vm.isLoaded {
            NavigationView {
                VMDetailsView(vm: vm)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if vm.state == .started, flClashServer?.capabilities?.contains(.hasFlClashControls) == true {
                            Button { showingFlClash = true } label: { Label("FlClash…", systemImage: "network") }
                        }
                    }
                    .sheet(isPresented: $showingFlClash) {
                        if flClashServer != nil {
                            UTMRemoteFlClash(server: { [weak vm] in
                                guard let spice = vm?.wrapped as? UTMRemoteSpiceVirtualMachine,
                                      spice.config.networks.contains(where: { $0.mode == .flClash }) else {
                                    return nil
                                }
                                return spice.server
                            }, id: vm.id, name: vm.config?.information.name ?? "FlClash") { showingFlClash = false }
                        }
                    }
            }
            .navigationViewStyle(.stack)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let remote = vm as? VMRemoteData, remote.backend == .apple {
                        UTMRemoteAppleVMControlsView(vm: remote)
                    } else {
                        Text((vm as? VMRemoteData)?.unavailableReason ?? NSLocalizedString("Loading…", comment: "Remote library"))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// The server makes and imports its virtual machines itself, so only the help links are offered here.
private struct RemoteLibraryHelpLinks: View {
    var body: some View {
        HStack(spacing: 16) {
            Link(destination: URL(string: "https://docs.getutm.app/basics/basics/")!) {
                Text("User Guide").frame(minHeight: 44)
            }
            Link(destination: URL(string: "https://docs.getutm.app/")!) {
                Text("Support").frame(minWidth: 44, minHeight: 44)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}
#endif

/// Says what the list waits for from the Mac, under the spinner that shows it is busy. The list
/// cannot be used meanwhile, so the note offers to leave for another Mac.
private struct RemoteActivityNote: View {
    let activity: UTMRemoteData.RemoteActivity?
    let onSwitchServer: () -> Void
    @State private var shownActivity: UTMRemoteData.RemoteActivity?

    var body: some View {
        Group {
            if let activity = shownActivity {
                HStack(spacing: 12) {
                    Text(message(for: activity))
                    Button("Switch Server", action: onSwitchServer)
                        .font(.callout.weight(.semibold))
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 32)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut, value: shownActivity)
        .task(id: activity) {
            if activity == .loadingList {
                // a list that loads at once needs no note
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else {
                    return
                }
            }
            shownActivity = activity
        }
    }

    private func message(for activity: UTMRemoteData.RemoteActivity) -> LocalizedStringKey {
        switch activity {
        case .loadingList:
            return "Loading virtual machines…"
        case .reconnecting:
            return "Reconnecting to the Mac…"
        }
    }
}
