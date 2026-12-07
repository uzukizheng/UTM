//
// Copyright © 2022 osy. All rights reserved.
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

struct UTMUnavailableVMView: View {
    @ObservedObject var vm: VMData
    @EnvironmentObject private var data: UTMData
    
    var body: some View {
        #if os(macOS)
        if let remoteVM = vm as? VMRemoteData {
            RemoteUnavailableVMRow(vm: remoteVM)
        } else {
            placeholder
        }
        #else
        placeholder
        #endif
    }

    private var placeholder: some View {
        UTMPlaceholderVMView(title: vm.detailsTitleLabel,
                             subtitle: subtitle,
                             progress: nil,
                             imageOverlaySystemName: imageOverlaySystemName,
                             popover: {
                             #if WITH_REMOTE
                                 UnsupportedVMDetailsView(vm: vm)
                             #else
                                 WrappedVMDetailsView(path: vm.pathUrl.path, onRemove: remove)
                             #endif
                             },
                             onRemove: remove)
    }
    
    private func remove() {
        data.listRemove(vm: vm)
    }

    #if WITH_REMOTE
    /// An Apple virtual machine on the Mac is never loaded here, but its controls and display work:
    /// it shows its state, not that it is unavailable.
    private var remoteAppleVM: VMRemoteData? {
        guard let remoteVM = vm as? VMRemoteData, remoteVM.backend == .apple else {
            return nil
        }
        return remoteVM
    }
    #endif

    private var subtitle: String {
        #if WITH_REMOTE
        if let remoteVM = remoteAppleVM {
            return remoteVM.remoteStateDescription
        }
        #endif
        return vm.detailsSubtitleLabel
    }

    private var imageOverlaySystemName: String {
        #if WITH_REMOTE
        if let remoteVM = remoteAppleVM {
            switch remoteVM.remoteState {
            case .started: return "play.circle.fill"
            case .paused: return "pause.circle.fill"
            default: return "power.circle.fill"
            }
        }
        #endif
        return "questionmark.circle.fill"
    }
}

fileprivate struct WrappedVMDetailsView: View {
    let path: String
    let onRemove: () -> Void
    
    /// Check if the path in this wrapped VM is accessible
    var isAccessible: Bool {
        FileManager.default.fileExists(atPath: path)
    }
    
    var body: some View {
        VStack(alignment: .center) {
            Text(isAccessible ? "This virtual machine must be re-added to UTM by opening it with Finder. You can find it at the path: \(path)"
                 : "This virtual machine cannot be found at: \(path)")
                .lineLimit(nil)
                .padding()
            
            Button(role: .cancel, action: onRemove) {
                Label("Remove", systemImage: "xmark.circle")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .padding([.bottom, .leading, .trailing])
        }
        #if os(macOS)
        .frame(width: 230)
        #else
        .padding()
        #endif
    }
}

#if os(macOS)
/// A virtual machine on another Mac that this one cannot show, and why, or one still loading. It is not removed from
/// here, as the list is the other Mac's.
fileprivate struct RemoteUnavailableVMRow: View {
    @ObservedObject var vm: VMRemoteData

    private var reason: String {
        // the Mac has not said what the virtual machine is yet
        vm.unavailableReason ?? NSLocalizedString("Loading…", comment: "UTMUnavailableVMView")
    }

    var body: some View {
        HStack(alignment: .center) {
            Image(systemName: "desktopcomputer")
                .resizable()
                .frame(width: 30.0, height: 30.0)
                .aspectRatio(contentMode: .fit)
                .overlay(
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(Font.caption.weight(Font.Weight.medium))
                        .offset(y: -5)
                )
            VStack(alignment: .leading) {
                Text(vm.detailsTitleLabel)
                    .font(.headline)
                Text(reason)
                    .font(.caption)
                    .lineLimit(2)
            }
        }
        .foregroundColor(.gray)
        .padding([.top, .bottom], 10)
        .help(reason)
    }
}
#endif

#if WITH_REMOTE
fileprivate struct UnsupportedVMDetailsView: View {
    @ObservedObject var vm: VMData

    var body: some View {
        VStack(alignment: .center) {
            if let remotevm = vm as? VMRemoteData, remotevm.backend == .apple {
                // an Apple VM runs only on the Mac, but its display can be streamed here
                UTMRemoteAppleVMControlsView(vm: remotevm)
            } else if let remotevm = vm as? VMRemoteData, let reason = remotevm.unavailableReason {
                Text(reason)
                    .lineLimit(nil)
            } else {
                Text("This VM is unavailable.")
            }
        }
        #if os(macOS)
        .frame(width: 230)
        #else
        .padding()
        #endif
    }
}
#endif

struct UTMUnavailableVMView_Previews: PreviewProvider {
    static var previews: some View {
        UTMUnavailableVMView(vm: VMData(from: UTMRegistryEntry.empty))
    }
}
