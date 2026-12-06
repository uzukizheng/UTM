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

/// Wizard page to pick the devices of a USB KVM.
struct VMWizardKVMView: View {
    @ObservedObject var wizardState: VMWizardState

    var body: some View {
        VMWizardContent("USB KVM") {
            Section {
                Text("Plug the KVM's host port into this Mac, and its other port and HDMI into the computer to control. Then pick the KVM's video capture device and serial port.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VMConfigKVMDevicesSections(device: $wizardState.kvmDevice, isPickingOnlyDevices: true)
        }
    }
}

struct VMWizardKVMView_Previews: PreviewProvider {
    @StateObject static var wizardState = VMWizardState()

    static var previews: some View {
        VMWizardKVMView(wizardState: wizardState)
    }
}
