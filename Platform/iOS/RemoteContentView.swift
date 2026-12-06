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
