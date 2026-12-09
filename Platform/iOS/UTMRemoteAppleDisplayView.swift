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

import AVFoundation
import Combine
import CoreTelephony
import Network
import SwiftUI
import UIKit

/// The display. On a screen taller than wide, the picture sits above a Mac keyboard and trackpad, as
/// on a MacBook; on a wider one the picture fills it, and the keyboard floats over it. On the picture,
/// a tap clicks there, two fingers tap for a right click and scroll, and, as on a touch screen, a finger
/// drags and a long press right-clicks; with Touch Screen off, a finger moves the pointer and a long
/// press drags.
struct UTMRemoteAppleDisplayView: View {
    @ObservedObject var display: UTMRemoteAppleDisplay
    /// Called when the user asks to connect again, as the picture did not come back by itself.
    let onReconnect: () -> Void
    /// Called when the user closes the display.
    let onClose: () -> Void
    /// The least room the status strip takes above the picture, where the screen has no safe area there.
    private static let minimumStatusBarHeight: CGFloat = 20
    @AppStorage("RemoteKeyboardTheme") private var theme = UTMRemoteKeyboardTheme.silver
    @AppStorage(UTMRemoteAppleDisplay.frameRateKey) private var frameRate = 60
    @AppStorage(UTMRemoteAppleDisplay.bitrateKey) private var bitrate = 0
    @AppStorage("RemoteDisplayAudio") private var isAudioEnabled = true
    @AppStorage("RemoteDisplayTouchScreen") private var isTouchScreen = true
    @State private var isDeckShown = true
    @State private var isFloatingKeyboardShown = false
    @State private var floatingKeyboardOffset = CGSize.zero
    @State private var isToolbarExpanded = false
    /// What the latest copy or paste did, shown for a moment below the buttons.
    @State private var shownClipboardNote: UTMRemoteAppleDisplay.ClipboardNote?
    /// Whether to offer to import this device's new clipboard text into the virtual machine.
    @State private var isImportOffered = false
    @State private var imports = 0
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var keyboard: UTMRemoteMacKeyboardModel
    @StateObject private var deviceStatus = UTMRemoteDeviceStatus()

    init(display: UTMRemoteAppleDisplay, onReconnect: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.display = display
        self.onReconnect = onReconnect
        self.onClose = onClose
        _keyboard = StateObject(wrappedValue: UTMRemoteMacKeyboardModel { scanCode, isDown in
            display.key(scanCode, isDown: isDown)
        })
    }

    var body: some View {
        GeometryReader { geometry in
            let isWide = geometry.size.width > geometry.size.height
            ZStack {
                if !isWide && isDeckShown {
                    macBook
                } else {
                    picture(isWide: isWide)
                }
                if let reason = display.closedReason {
                    Text(reason)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .background(LandscapeWhenClosed())
        .statusBarHidden()
        .onChange(of: frameRate) { newValue in
            Task {
                await display.setFrameRate(newValue)
            }
        }
        .onChange(of: bitrate) { newValue in
            display.setBitrate(newValue)
        }
        .onChange(of: isAudioEnabled) { newValue in
            display.setAudioEnabled(newValue)
        }
        .onAppear {
            display.setAudioEnabled(isAudioEnabled)
            offerImportIfNeeded()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                offerImportIfNeeded()
            } else {
                // a key held now may never be released
                display.stopKeyRepeat()
            }
        }
        .onChange(of: display.canShareClipboard) { _ in
            offerImportIfNeeded()
        }
        .onChange(of: display.clipboardNote) { newValue in
            showClipboardNote(newValue)
        }
        .onDisappear {
            display.close()
        }
    }

    /// The picture above the keyboard deck, as on a MacBook. With the status bar gone, the picture goes
    /// up as far as the screen's rounded corners and anything covering the screen, such as a camera,
    /// allow. On a foldable phone it stays above the fold, where an Apple logo sits instead.
    private var macBook: some View {
        GeometryReader { screen in
            let layout = UTMRemoteMacBookLayout(screen: screen, video: display.size)
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    Color.black
                    remoteScreen(showsCursor: true)
                        .frame(width: layout.picture.width, height: layout.picture.height)
                        .padding(.leading, layout.picture.minX)
                        .padding(.top, layout.picture.minY)
                    if let hinge = layout.hinge {
                        Image(systemName: "apple.logo")
                            .font(.system(size: min(hinge.height * 0.5, 16)))
                            .foregroundColor(Color(white: 0.4))
                            .frame(width: screen.size.width, height: hinge.height)
                            .padding(.top, hinge.minY)
                    }
                    statusBar(width: screen.size.width, height: layout.picture.minY, cornerRadius: layout.cornerRadius, isWide: false)
                }
                .frame(height: layout.deckTop)
                UTMRemoteKeyboardDeck(model: keyboard, display: display, theme: theme)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    /// The picture across the screen, under the strip where the status bar was. On a screen wider than
    /// tall, the picture sits in the middle, with as much black below it as above, and the Mac keyboard
    /// floats over it.
    private func picture(isWide: Bool) -> some View {
        GeometryReader { screen in
            let video = display.size
            let aspect = video.width > 0 && video.height > 0 ? video.height / video.width : 0.625
            let minimumStrip = max(screen.safeAreaInsets.top, Self.minimumStatusBarHeight)
            // both bars at least as tall as the strip needs and the home indicator takes
            let minimumMargin = isWide ? max(minimumStrip, screen.safeAreaInsets.bottom) : minimumStrip
            let height = max(0, min(screen.size.width * aspect, screen.size.height - minimumMargin * (isWide ? 2 : 1)))
            let stripHeight = isWide ? (screen.size.height - height) / 2 : minimumStrip
            ZStack(alignment: .top) {
                Color.black
                remoteScreen(showsCursor: false)
                    .frame(width: height / aspect, height: height)
                    .padding(.top, stripHeight)
                if isWide && isFloatingKeyboardShown {
                    UTMRemoteFloatingKeyboard(model: keyboard, theme: theme, width: min(screen.size.width * 0.62, 760), offset: $floatingKeyboardOffset)
                        .padding(.bottom, 12 + screen.safeAreaInsets.bottom)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                statusBar(width: screen.size.width, height: stripHeight, cornerRadius: UTMRemoteMacBookLayout.cornerRadius(of: screen), isWide: isWide)
            }
        }
        // on a wide screen the bottom bar reaches the bottom edge, to match the top one
        .ignoresSafeArea(.container, edges: isWide ? .all : [.top, .horizontal])
    }

    /// The picture, and while it comes back, the last one shown before, with a note that says why.
    private func remoteScreen(showsCursor: Bool) -> some View {
        DisplayRepresentable(display: display, showsCursor: showsCursor, isTouchScreen: isTouchScreen)
            .overlay {
                if let recovery = display.recovery {
                    ZStack {
                        if let picture = display.keptPicture {
                            Image(uiImage: picture)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .overlay(Color.black.opacity(0.25))
                                .allowsHitTesting(false)
                        }
                        UTMRemoteRecoveryNote(recovery: recovery, onReconnect: onReconnect) {
                            display.close()
                            onClose()
                        }
                        .padding()
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.25), value: display.recovery)
    }

    /// The strip where the status bar was, across the top of the screen, and the display's buttons,
    /// which open below it on demand.
    private func statusBar(width: CGFloat, height: CGFloat, cornerRadius: CGFloat, isWide: Bool) -> some View {
        let inset = UTMRemoteMacBookLayout.cornerInset(radius: cornerRadius, atHeight: height / 2) + 10
        return VStack(alignment: .trailing, spacing: 0) {
            UTMRemoteStatusBar(status: deviceStatus, traffic: display.traffic, isRelayed: display.isRelayed, isExpanded: $isToolbarExpanded)
                .padding(.horizontal, inset)
                .frame(width: width, height: height)
            if isToolbarExpanded {
                toolbar(isWide: isWide)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if isImportOffered {
                importOffer
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .transition(.opacity)
            }
            if let note = shownClipboardNote {
                Text(note.text)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .frame(width: width, alignment: .trailing)
    }

    /// The display's buttons, in a capsule that opens below the status strip.
    private func toolbar(isWide: Bool) -> some View {
        HStack {
            toolbarButtons(isWide: isWide)
        }
        .labelStyle(.iconOnly)
        .font(.title2)
        .padding(8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func toolbarButtons(isWide: Bool) -> some View {
        Button {
            if isWide {
                isFloatingKeyboardShown.toggle()
            } else {
                isDeckShown.toggle()
            }
        } label: {
            Label("Keyboard", systemImage: "keyboard")
        }
        Menu {
            Picker(selection: $frameRate) {
                ForEach(UTMRemoteAppleDisplay.frameRates, id: \.self) { frameRate in
                    Text("\(frameRate) fps").tag(frameRate)
                }
            } label: {
                Label("Frame Rate", systemImage: "film")
            }
            Picker(selection: $bitrate) {
                ForEach(UTMRemoteAppleDisplay.bitrates, id: \.self) { bitrate in
                    if bitrate > 0 {
                        Text("\(bitrate / 1_000_000) Mbit/s").tag(bitrate)
                    } else {
                        Text("Automatic").tag(bitrate)
                    }
                }
            } label: {
                Label("Bitrate", systemImage: "speedometer")
            }
            Picker(selection: $theme) {
                ForEach(UTMRemoteKeyboardTheme.allCases) { theme in
                    Text(theme.title).tag(theme)
                }
            } label: {
                Label("Keyboard Color", systemImage: "paintpalette")
            }
            Toggle(isOn: $isTouchScreen) {
                Label("Touch Screen", systemImage: "hand.point.up.left")
            }
            Toggle(isOn: $isAudioEnabled) {
                Label("Sound", systemImage: "speaker.wave.2")
            }
            if let reason = display.audioUnavailableReason {
                Text(reason)
            }
        } label: {
            Label("Display Options", systemImage: "slider.horizontal.3")
        }
        .pickerStyle(.menu)
        Button {
            display.close()
            onClose()
        } label: {
            Label("Close", systemImage: "xmark.circle")
        }
    }

    /// Offers to put this device's clipboard text in the virtual machine's. The system's paste button reads the
    /// clipboard without asking the user's permission.
    private var importOffer: some View {
        HStack(spacing: 12) {
            Text("Import the clipboard's text into the virtual machine?")
                .font(.callout)
            if #available(iOS 16, *) {
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in
                        dismissImportOffer()
                        display.importToVirtualMachine(strings.joined(separator: "\n"))
                    }
                }
                .labelStyle(.titleOnly)
                .buttonBorderShape(.capsule)
            } else {
                Button("Import") {
                    dismissImportOffer()
                    if let text = UIPasteboard.general.string {
                        display.importToVirtualMachine(text)
                    }
                }
            }
            Button(action: dismissImportOffer) {
                Image(systemName: "xmark")
            }
            .accessibilityLabel(Text("Close"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }

    /// Offers the import when this device's clipboard has text the virtual machine's may not, for a while.
    private func offerImportIfNeeded() {
        guard display.hasNewDeviceClipboardText else {
            return
        }
        imports += 1
        let offer = imports
        withAnimation {
            isImportOffered = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10 * NSEC_PER_SEC)
            if imports == offer {
                dismissImportOffer()
            }
        }
    }

    private func dismissImportOffer() {
        imports += 1
        withAnimation {
            isImportOffered = false
        }
    }

    /// Shows what a copy or a paste did, for longer when it failed.
    private func showClipboardNote(_ note: UTMRemoteAppleDisplay.ClipboardNote?) {
        guard let note = note else {
            return
        }
        withAnimation {
            shownClipboardNote = note
        }
        if !note.isFailure {
            // the virtual machine's clipboard has this device's text now
            dismissImportOffer()
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: (note.isFailure ? 6 : 2) * NSEC_PER_SEC)
            if shownClipboardNote == note {
                withAnimation {
                    shownClipboardNote = nil
                }
            }
        }
    }
}

/// Says why the picture is still, or black, while it comes back, and offers to connect again when it
/// does not.
private struct UTMRemoteRecoveryNote: View {
    let recovery: UTMRemoteAppleDisplay.Recovery
    let onReconnect: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                if recovery != .stalled {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                }
                Text(message)
            }
            if recovery == .stalled {
                HStack(spacing: 12) {
                    Button(action: onReconnect) {
                        Text("Reconnect")
                    }
                    Button(action: onClose) {
                        Text("Close")
                    }
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
        }
        .font(.callout)
        .foregroundColor(.white)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        // touches go on to the picture, except to the buttons
        .allowsHitTesting(recovery == .stalled)
    }

    private var message: LocalizedStringKey {
        switch recovery {
        case .resuming:
            return "Resuming the display…"
        case .reconnecting:
            return "Reconnecting to the Mac…"
        case .stalled:
            return "The display did not come back."
        }
    }
}

/// Where the picture, a foldable phone's fold and the keyboard deck go on a screen taller than wide, in
/// the space of a reader that starts at the top of the screen.
private struct UTMRemoteMacBookLayout {
    private static let minimumHingeHeight: CGFloat = 28
    private static let occlusionGap: CGFloat = 4

    /// The picture: as large as fits, at its own shape.
    let picture: CGRect
    /// A band across the fold, which the picture stays clear of.
    let hinge: CGRect?
    /// Where the keyboard deck starts.
    let deckTop: CGFloat
    /// The radius of the screen's top corners, or 0 if it is not known.
    let cornerRadius: CGFloat

    /// The radius of the top corners of a screen that `screen` covers from its top edge.
    static func cornerRadius(of screen: GeometryProxy) -> CGFloat {
        if #available(iOS 27.0, *), let radii = screen.concentricCornerRadii {
            return max(radii.topLeading, radii.topTrailing)
        }
        return 0
    }

    /// How far from the side of the screen something `y` from its top has to be to clear a rounded corner.
    static func cornerInset(radius: CGFloat, atHeight y: CGFloat) -> CGFloat {
        guard radius > 0, y < radius else {
            return 0
        }
        return radius - (radius * radius - (radius - y) * (radius - y)).squareRoot()
    }

    init(screen: GeometryProxy, video: CGSize) {
        let cornerRadius = Self.cornerRadius(of: screen)
        var occlusions: [CGRect]?
        var fold: CGRect?
        if #available(iOS 27.1, *) {
            occlusions = screen.reservedRegions(kind: .occlusion).map(\.frame)
            fold = screen.reservedRegions(kind: .division, options: .includeInactive)
                .map { region in
                    let margins = region.margins
                    return CGRect(x: region.frame.minX - margins.leading,
                                  y: region.frame.minY - margins.top,
                                  width: region.frame.width + margins.leading + margins.trailing,
                                  height: region.frame.height + margins.top + margins.bottom)
                }
                .first { $0.width > $0.height }
        }
        self.init(size: screen.size, safeTop: screen.safeAreaInsets.top, video: video, cornerRadius: cornerRadius, occlusions: occlusions, fold: fold)
    }

    /// - Parameter occlusions: What covers the screen, or nil if that is not known: the picture then
    ///   starts no higher than the safe area.
    init(size: CGSize, safeTop: CGFloat, video: CGSize, cornerRadius radius: CGFloat, occlusions: [CGRect]?, fold: CGRect?) {
        let aspect = video.width > 0 && video.height > 0 ? video.height / video.width : 0.625
        let hinge = fold.map { fold in
            // room for the logo where the fold itself is thin
            let height = max(fold.height, Self.minimumHingeHeight)
            return CGRect(x: 0, y: fold.midY - height / 2, width: size.width, height: height)
        }
        let bottom = hinge?.minY ?? size.height - UTMRemoteKeyboardDeck.minimumHeight(forWidth: size.width)
        let topOcclusions = (occlusions ?? []).filter { $0.maxY < size.height / 4 }
        // a wider picture comes nearer the corners, so it has to start lower
        func top(forWidth width: CGFloat) -> CGFloat {
            let margin = (size.width - width) / 2
            var top = occlusions == nil ? safeTop : 0
            // its corners stay inside the screen's rounded ones
            top = max(top, Self.cornerInset(radius: radius, atHeight: margin))
            for occlusion in topOcclusions where occlusion.maxX > margin && occlusion.minX < size.width - margin {
                top = max(top, occlusion.maxY + Self.occlusionGap)
            }
            return top
        }
        // the tallest picture that still fits above the bottom
        var low: CGFloat = 0
        var high = max(0, min(size.width * aspect, bottom))
        for _ in 0..<24 {
            let height = (low + high) / 2
            if top(forWidth: height / aspect) + height <= bottom {
                low = height
            } else {
                high = height
            }
        }
        let width = low / aspect
        picture = CGRect(x: (size.width - width) / 2, y: top(forWidth: width), width: width, height: low)
        self.hinge = hinge
        deckTop = hinge?.maxY ?? picture.maxY
        cornerRadius = radius
    }
}

/// The phone's battery and network, which the display shows in place of the status bar it hides.
@MainActor
private final class UTMRemoteDeviceStatus: ObservableObject {
    enum Link: Equatable {
        case none
        case wifi
        case wired
        /// With its generation, such as 5G, when it is known.
        case cellular(String?)
        case other
    }

    @Published private(set) var link = Link.none
    @Published private(set) var batteryLevel: Float = -1
    @Published private(set) var isCharging = false

    private let monitor = NWPathMonitor()
    private let telephony = CTTelephonyNetworkInfo()
    private var cancellables: Set<AnyCancellable> = []

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBattery()
        NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateBattery()
            }
            .store(in: &cancellables)
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.update(path)
            }
        }
        monitor.start(queue: DispatchQueue(label: "UTM Remote Network Status"))
    }

    deinit {
        monitor.cancel()
    }

    var batteryPercent: Int? {
        batteryLevel >= 0 ? Int((batteryLevel * 100).rounded()) : nil
    }

    var batterySymbol: String {
        if isCharging {
            return "battery.100.bolt"
        }
        switch batteryLevel {
        case ..<0:
            return "battery.100"
        case ..<0.13:
            return "battery.0"
        case ..<0.38:
            return "battery.25"
        case ..<0.63:
            return "battery.50"
        case ..<0.88:
            return "battery.75"
        default:
            return "battery.100"
        }
    }

    var batteryColor: Color {
        if isCharging {
            return .green
        } else if batteryLevel >= 0 && batteryLevel < 0.2 {
            return .red
        } else {
            return .white
        }
    }

    private func updateBattery() {
        let device = UIDevice.current
        batteryLevel = device.batteryLevel
        isCharging = device.batteryState == .charging || device.batteryState == .full
    }

    private func update(_ path: NWPath) {
        if path.status != .satisfied {
            link = .none
        } else if path.usesInterfaceType(.wifi) {
            link = .wifi
        } else if path.usesInterfaceType(.wiredEthernet) {
            link = .wired
        } else if path.usesInterfaceType(.cellular) {
            link = .cellular(cellularGeneration)
        } else {
            link = .other
        }
    }

    /// The generation of the mobile network carrying data.
    private var cellularGeneration: String? {
        let technologies = telephony.serviceCurrentRadioAccessTechnology ?? [:]
        guard let technology = telephony.dataServiceIdentifier.flatMap({ technologies[$0] }) ?? technologies.values.first else {
            return nil
        }
        switch technology {
        case CTRadioAccessTechnologyNR, CTRadioAccessTechnologyNRNSA:
            return "5G"
        case CTRadioAccessTechnologyLTE:
            return "4G"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA, CTRadioAccessTechnologyHSUPA,
             CTRadioAccessTechnologyCDMAEVDORev0, CTRadioAccessTechnologyCDMAEVDORevA, CTRadioAccessTechnologyCDMAEVDORevB,
             CTRadioAccessTechnologyeHRPD:
            return "3G"
        case CTRadioAccessTechnologyEdge, CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyCDMA1x:
            return "2G"
        default:
            return nil
        }
    }
}

/// Where the hidden status bar was: the phone's network and how it reaches the Mac on one side, its
/// battery on the other, and a button that opens or hides the display's buttons.
private struct UTMRemoteStatusBar: View {
    @ObservedObject var status: UTMRemoteDeviceStatus
    @ObservedObject var traffic: UTMRemoteTrafficMeter
    let isRelayed: Bool
    @Binding var isExpanded: Bool

    var body: some View {
        HStack(spacing: 6) {
            link
            Image(systemName: isRelayed ? "cloud" : "link")
                .accessibilityLabel(isRelayed ? Text("Through the relay") : Text("Direct connection"))
            Text(verbatim: "↓ \(UTMRemoteTrafficMeter.format(traffic.received))  ↑ \(UTMRemoteTrafficMeter.format(traffic.sent))")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
                .padding(.leading, 4)
            if let roundTrip = traffic.roundTrip {
                HStack(spacing: 2) {
                    Image(systemName: "stopwatch")
                    Text(verbatim: "\(Int(roundTrip.rounded())) ms")
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundColor(UTMRemoteTrafficMeter.color(ofRoundTrip: roundTrip))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Round trip to the Mac"))
                .accessibilityValue(Text(verbatim: "\(Int(roundTrip.rounded())) ms"))
                .padding(.leading, 4)
            }
            Spacer(minLength: 16)
            if let percent = status.batteryPercent {
                Text(verbatim: "\(percent)%")
            }
            Image(systemName: status.batterySymbol)
                .foregroundColor(status.batteryColor)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                Image(systemName: isExpanded ? "chevron.up" : "slider.horizontal.3")
                    .frame(width: 36, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Display Options"))
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundColor(.white)
    }

    @ViewBuilder
    private var link: some View {
        switch status.link {
        case .wifi:
            Image(systemName: "wifi")
        case .wired:
            Image(systemName: "cable.connector")
        case .cellular(let generation?):
            Text(verbatim: generation)
        case .cellular(nil):
            Image(systemName: "antenna.radiowaves.left.and.right")
        case .other:
            Image(systemName: "network")
        case .none:
            Image(systemName: "wifi.slash")
        }
    }
}

/// Keeps the window in landscape while a foldable phone is closed: in portrait on the outer screen of
/// iPhone Duo, the keyboard deck takes most of the screen and leaves the picture small. Open, the inner
/// screen turns as before, and phones without a hinge are not affected.
private struct LandscapeWhenClosed: UIViewRepresentable {
    func makeUIView(context: Context) -> HingeView {
        HingeView()
    }

    func updateUIView(_ view: HingeView, context: Context) {
    }

    final class HingeView: UIView {
        private var isClosed = false

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            if #available(iOS 27.1, *) {
                // told the hinge's state at once and on every change, and nil without a hinge
                addInteraction(UIHingeInteraction { [weak self] _, update in
                    self?.setClosed(update.hinge?.status == .closed)
                })
            }
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow !== window {
                // once the display closes, the list in the same window turns freely again
                window?.rootViewController?.supportedInterfaceOrientationsOverride = nil
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        private func setClosed(_ isClosed: Bool) {
            guard isClosed != self.isClosed else {
                return
            }
            self.isClosed = isClosed
            apply()
        }

        private func apply() {
            guard let window = window, let root = window.rootViewController else {
                return
            }
            root.supportedInterfaceOrientationsOverride = isClosed ? .landscape : nil
            if isClosed, #available(iOS 16, *) {
                window.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
            }
        }
    }
}

private struct DisplayRepresentable: UIViewRepresentable {
    let display: UTMRemoteAppleDisplay
    /// Whether to draw the pointer: a trackpad moves it without touching the picture.
    let showsCursor: Bool
    let isTouchScreen: Bool

    func makeUIView(context: Context) -> RemoteAppleDisplayUIView {
        RemoteAppleDisplayUIView(display: display)
    }

    func updateUIView(_ view: RemoteAppleDisplayUIView, context: Context) {
        view.videoSize = display.size
        view.showsCursor = showsCursor
        view.isTouchScreen = isTouchScreen
    }
}

private final class RemoteAppleDisplayUIView: UIView, UIKeyInput {
    private let display: UTMRemoteAppleDisplay
    private var dragButtons = 0
    /// As on a touch screen, a finger drags and holding it right-clicks. Otherwise a finger moves the
    /// pointer, and holding it first makes it drag.
    var isTouchScreen = true
    var videoSize = CGSize.zero {
        didSet {
            updateCursor()
        }
    }
    var showsCursor = false {
        didSet {
            cursor.isHidden = !showsCursor
            updateCursor()
        }
    }
    private let cursor = CAShapeLayer()
    private var pointerObserver: AnyCancellable?
    private let noKeyboard = UIView(frame: .zero)

    /// An arrow with its tip at the origin.
    private static let arrow: CGPath = {
        let path = UIBezierPath()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 0, y: 17))
        path.addLine(to: CGPoint(x: 4.2, y: 13))
        path.addLine(to: CGPoint(x: 7, y: 19.5))
        path.addLine(to: CGPoint(x: 9.6, y: 18.4))
        path.addLine(to: CGPoint(x: 6.9, y: 12))
        path.addLine(to: CGPoint(x: 12, y: 12))
        path.close()
        return path.cgPath
    }()

    init(display: UTMRemoteAppleDisplay) {
        self.display = display
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(display.layer)
        cursor.path = Self.arrow
        cursor.fillColor = UIColor.black.cgColor
        cursor.strokeColor = UIColor.white.cgColor
        cursor.lineWidth = 1.5
        cursor.lineJoin = .round
        cursor.anchorPoint = .zero
        cursor.bounds = CGRect(x: 0, y: 0, width: 13, height: 20)
        cursor.isHidden = true
        layer.addSublayer(cursor)
        pointerObserver = display.pointer.sink { [weak self] _ in
            self?.updateCursor()
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped(_:)))
        rightTap.numberOfTouchesRequired = 2
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.3
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = []
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.allowedScrollTypesMask = .all
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        for recognizer in [tap, rightTap, press, pan, scroll, hover] {
            addGestureRecognizer(recognizer)
        }
        pan.require(toFail: press)
        // no undo, redo or paste bar above the keyboard: keys go to the virtual machine
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.layer.frame = bounds
        CATransaction.commit()
        updateCursor()
    }

    /// Where the picture is in the view.
    private var videoRect: CGRect {
        videoSize.width > 0 && videoSize.height > 0 ? AVMakeRect(aspectRatio: videoSize, insideRect: bounds) : bounds
    }

    /// A point of the view as a point of the frame, from 0 to 1 from the top left.
    private func framePoint(_ point: CGPoint) -> CGPoint {
        let video = videoRect
        return CGPoint(x: min(max((point.x - video.minX) / max(video.width, 1), 0), 1),
                       y: min(max((point.y - video.minY) / max(video.height, 1), 0), 1))
    }

    private func updateCursor() {
        guard showsCursor else {
            return
        }
        let video = videoRect
        let point = display.pointer.value
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursor.position = CGPoint(x: video.minX + point.x * video.width, y: video.minY + point.y * video.height)
        CATransaction.commit()
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: framePoint(recognizer.location(in: self)), button: 1)
    }

    @objc private func rightTapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: framePoint(recognizer.location(in: self)), button: 2)
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        let point = framePoint(recognizer.location(in: self))
        if isTouchScreen {
            if recognizer.state == .began {
                display.click(at: point, button: 2)
            }
            return
        }
        switch recognizer.state {
        case .began:
            dragButtons = 1
            display.movePointer(to: point, buttons: 1)
        case .changed:
            display.movePointer(to: point, buttons: dragButtons)
        default:
            dragButtons = 0
            display.movePointer(to: point, buttons: 0)
        }
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        let location = recognizer.location(in: self)
        guard isTouchScreen else {
            display.movePointer(to: framePoint(location), buttons: 0)
            return
        }
        switch recognizer.state {
        case .began:
            // the drag starts where the finger came down, before it moved far enough to count as one
            let translation = recognizer.translation(in: self)
            let start = framePoint(CGPoint(x: location.x - translation.x, y: location.y - translation.y))
            dragButtons = 1
            display.movePointer(to: start, buttons: 0)
            display.movePointer(to: start, buttons: 1)
            display.movePointer(to: framePoint(location), buttons: 1)
        case .changed:
            display.movePointer(to: framePoint(location), buttons: 1)
        default:
            dragButtons = 0
            display.movePointer(to: framePoint(location), buttons: 0)
        }
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        // the deltas are a scroll wheel's, and in a guest with natural scrolling (macOS's default) turning
        // the wheel up moves the content up: fingers moving up turn it up, so the content follows them
        display.scroll(deltaX: -Double(translation.x), deltaY: -Double(translation.y))
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        display.movePointer(to: framePoint(recognizer.location(in: self)), buttons: dragButtons)
    }

    // MARK: - Keyboard

    override var canBecomeFirstResponder: Bool {
        true
    }

    /// No software keyboard: the on-screen Mac keyboard takes its place. As first responder, the view
    /// still gets a hardware keyboard's keys.
    override var inputView: UIView? {
        noKeyboard
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // a hardware keyboard works without showing the software one
        if window != nil {
            becomeFirstResponder()
        }
    }

    var hasText: Bool {
        true
    }

    /// iOS's three-finger editing gestures, undo and copy, would take the trackpad's swipes.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        .none
    }

    func insertText(_ text: String) {
        if text == "\n" {
            display.key(0x1C, isDown: true)
            display.key(0x1C, isDown: false)
        } else {
            display.type(Self.typeable(text))
        }
    }

    /// Typographic punctuation a keyboard can still produce, as the ASCII that key presses make.
    private static func typeable(_ text: String) -> String {
        text.replacingOccurrences(of: "[“”„]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[‘’‚]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "…", with: "...")
            .replacingOccurrences(of: "—", with: "--")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    func deleteBackward() {
        display.key(0x0E, isDown: true)
        display.key(0x0E, isDown: false)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = presses.filter { press in
            guard let key = press.key else {
                return true
            }
            let scanCode = Int(hidToPs2(key.keyCode))
            guard scanCode != 0 else {
                return true
            }
            display.key(scanCode, isDown: true)
            return false
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = presses.filter { press in
            guard let key = press.key else {
                return true
            }
            let scanCode = Int(hidToPs2(key.keyCode))
            guard scanCode != 0 else {
                return true
            }
            display.key(scanCode, isDown: false)
            return false
        }
        if !unhandled.isEmpty {
            super.pressesEnded(unhandled, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}

extension VMRemoteData {
    /// The state of a virtual machine on the Mac, as words: an Apple virtual machine is not loaded
    /// here, so this is how the list and its controls show what it is doing.
    var remoteStateDescription: String {
        switch remoteState {
        case .stopped: return NSLocalizedString("Stopped", comment: "UTMRemoteAppleDisplay")
        case .starting: return NSLocalizedString("Starting", comment: "UTMRemoteAppleDisplay")
        case .started: return NSLocalizedString("Running", comment: "UTMRemoteAppleDisplay")
        case .pausing: return NSLocalizedString("Pausing", comment: "UTMRemoteAppleDisplay")
        case .paused: return NSLocalizedString("Paused", comment: "UTMRemoteAppleDisplay")
        case .resuming: return NSLocalizedString("Resuming", comment: "UTMRemoteAppleDisplay")
        case .saving: return NSLocalizedString("Saving", comment: "UTMRemoteAppleDisplay")
        case .restoring: return NSLocalizedString("Restoring", comment: "UTMRemoteAppleDisplay")
        case .stopping: return NSLocalizedString("Stopping", comment: "UTMRemoteAppleDisplay")
        }
    }
}

/// Power buttons for an Apple virtual machine on the Mac, and its display once it runs.
struct UTMRemoteAppleVMControlsView: View {
    @ObservedObject var vm: VMRemoteData
    @EnvironmentObject private var data: UTMData
    @AppStorage(UTMRemoteAppleDisplay.frameRateKey) private var frameRate = 60
    @AppStorage(UTMRemoteAppleDisplay.bitrateKey) private var bitrate = 0
    @State private var isBusy = false
    @State private var errorMessage: String?

    @State private var isVisible = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(vm.detailsTitleLabel)
                        .font(.title2.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(vm.remoteStateDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if vm.remoteState == .started {
                    Menu {
                        Button {
                            perform { try await $0.pauseVirtualMachine(id: vm.id) }
                        } label: {
                            Label("Pause", systemImage: "pause")
                        }
                        Button(role: .destructive) {
                            perform { try await $0.stopVirtualMachine(id: vm.id, method: .request) }
                        } label: {
                            Label("Stop", systemImage: "stop")
                        }
                    } label: {
                        Label("Power", systemImage: "power.circle")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                    }
                }
            }
            Group {
                switch vm.remoteState {
                case .stopped:
                    Button {
                        perform { _ = try await $0.startVirtualMachine(id: vm.id, options: []) }
                    } label: {
                        Label("Start", systemImage: "play.fill")
                    }
                case .started:
                    Button {
                        perform { server in
                            let display = UTMRemoteAppleDisplay(id: vm.id, name: vm.detailsTitleLabel, server: server)
                            try await display.open(frameRate: frameRate, bitrate: bitrate)
                            guard isVisible else {
                                display.close()
                                return
                            }
                            (data as? UTMRemoteData)?.appleDisplay = display
                        }
                    } label: {
                        Label("Open Display", systemImage: "display")
                    }
                case .paused:
                    Button {
                        perform { try await $0.resumeVirtualMachine(id: vm.id) }
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                    }
                default:
                    ProgressView()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            if let errorMessage = errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .lineLimit(nil)
            }
        }
        .disabled(isBusy)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task { await refreshState() }
    }

    private func perform(_ action: @escaping (UTMRemoteClient.Remote) async throws -> Void) {
        guard let remoteData = data as? UTMRemoteData else {
            return
        }
        isBusy = true
        errorMessage = nil
        Task { @MainActor in
            do {
                try await action(await remoteData.remoteClient.server)
            } catch {
                errorMessage = error.localizedDescription
            }
            await refreshState()
            isBusy = false
        }
    }

    /// Takes the state of the virtual machine from the Mac, which the buttons depend on: a change the Mac sends as it
    /// happens can be missed, as while the list loads again.
    private func refreshState() async {
        guard let remoteData = data as? UTMRemoteData, let server = await remoteData.remoteClient.server else {
            return
        }
        do {
            guard let item = try await server.getVirtualMachineInformation(for: [vm.id]).first(where: { $0.id == vm.id }) else {
                return
            }
            vm.isTakeoverAllowed = item.isTakeoverAllowed
            vm.remoteState = item.state
        } catch {
            logger.debug("Failed to get the state of \(vm.id) from the Mac: \(error)")
        }
    }
}
