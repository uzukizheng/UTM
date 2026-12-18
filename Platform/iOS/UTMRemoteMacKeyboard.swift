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
import UIKit

/// The colors of the keyboard deck, after the Mac's.
enum UTMRemoteKeyboardTheme: String, CaseIterable, Identifiable {
    case silver
    case spaceGray

    var id: Self {
        self
    }

    var title: LocalizedStringKey {
        switch self {
        case .silver: return "Silver"
        case .spaceGray: return "Space Gray"
        }
    }

    fileprivate var deck: Color {
        switch self {
        case .silver: return Color(red: 0.84, green: 0.85, blue: 0.87)
        case .spaceGray: return Color(red: 0.23, green: 0.23, blue: 0.25)
        }
    }

    fileprivate var trackpad: UIColor {
        switch self {
        case .silver: return UIColor(red: 0.76, green: 0.77, blue: 0.79, alpha: 1)
        case .spaceGray: return UIColor(red: 0.17, green: 0.17, blue: 0.19, alpha: 1)
        }
    }

    fileprivate var key: Color {
        Color(red: 0.10, green: 0.10, blue: 0.11)
    }

    fileprivate var litKey: Color {
        Color(red: 0.38, green: 0.38, blue: 0.41)
    }

    fileprivate var legend: Color {
        Color(white: 0.93)
    }
}

/// A key of the on-screen keyboard: the scan code it sends, and how it looks.
struct UTMRemoteMacKey: Identifiable {
    enum Role {
        /// Down while touched.
        case key
        /// Down while held for another key, or from a tap until the next key is let go.
        case modifier
        /// Switches the input source, as the globe key does: it sends control-space.
        case globe
    }

    let id: Int
    let scanCode: Int
    let label: String
    var shifted: String?
    /// In standard keys.
    var width: CGFloat = 1
    var role = Role.key
    var alignment = Alignment.center
}

/// A MacBook's US layout, each row 14.5 standard keys wide.
private enum MacKeyboardLayout {
    static let rowWidth: CGFloat = 14.5
    private static let keys = makeKeys()

    static var rows: [[UTMRemoteMacKey]] {
        keys.rows
    }

    /// Left, up, down, right.
    static var arrows: [UTMRemoteMacKey] {
        keys.arrows
    }

    private static func makeKeys() -> (rows: [[UTMRemoteMacKey]], arrows: [UTMRemoteMacKey]) {
        var nextID = 0
        func key(_ label: String, _ scanCode: Int, shifted: String? = nil, width: CGFloat = 1, role: UTMRemoteMacKey.Role = .key, alignment: Alignment = .center) -> UTMRemoteMacKey {
            nextID += 1
            return UTMRemoteMacKey(id: nextID, scanCode: scanCode, label: label, shifted: shifted, width: width, role: role, alignment: alignment)
        }
        let functionWidth = (rowWidth - 1.5) / 12
        let functions = (1...12).map { n in
            key("F\(n)", n <= 10 ? 0x3A + n : 0x4C + n, width: functionWidth)
        }
        let digits = zip("1234567890", "!@#$%^&*()").enumerated().map { index, pair in
            key(String(pair.0), 0x02 + index, shifted: String(pair.1))
        }
        let top = "QWERTYUIOP".enumerated().map { key(String($1), 0x10 + $0) }
        let home = "ASDFGHJKL".enumerated().map { key(String($1), 0x1E + $0) }
        let bottom = "ZXCVBNM".enumerated().map { key(String($1), 0x2C + $0) }
        // a Mac sold in China marks caps lock as the key that switches between Chinese and English
        let capsLock = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "中/英" : "caps lock"
        let rows = [
            [key("esc", 0x01, width: 1.5, alignment: .leading)] + functions,
            [key("`", 0x29, shifted: "~")] + digits + [
                key("-", 0x0C, shifted: "_"),
                key("=", 0x0D, shifted: "+"),
                key("delete", 0x0E, width: 1.5, alignment: .trailing),
            ],
            [key("tab", 0x0F, width: 1.5, alignment: .leading)] + top + [
                key("[", 0x1A, shifted: "{"),
                key("]", 0x1B, shifted: "}"),
                key("\\", 0x2B, shifted: "|"),
            ],
            [key(capsLock, 0x3A, width: 1.75, alignment: .leading)] + home + [
                key(";", 0x27, shifted: ":"),
                key("'", 0x28, shifted: "\""),
                key("return", 0x1C, width: 1.75, alignment: .trailing),
            ],
            [key("shift", 0x2A, width: 2.25, role: .modifier, alignment: .leading)] + bottom + [
                key(",", 0x33, shifted: "<"),
                key(".", 0x34, shifted: ">"),
                key("/", 0x35, shifted: "?"),
                key("shift", 0x36, width: 2.25, role: .modifier, alignment: .trailing),
            ],
            [
                key("🌐", 0, role: .globe),
                key("control", 0x1D, role: .modifier),
                key("option", 0x38, role: .modifier),
                key("command", 0xE05B, width: 1.25, role: .modifier),
                key("", 0x39, width: 5),
                key("command", 0xE05C, width: 1.25, role: .modifier),
                key("option", 0xE038, role: .modifier),
            ],
        ]
        let arrows = [key("◀", 0xE04B), key("▲", 0xE048), key("▼", 0xE050), key("▶", 0xE04D)]
        return (rows, arrows)
    }
}

/// What the keys send, and the modifiers they leave down.
@MainActor
final class UTMRemoteMacKeyboardModel: ObservableObject {
    /// Modifiers a tap left down: the next key gets them, then they are let go.
    @Published private(set) var latched: Set<Int> = []
    @Published fileprivate private(set) var resetCount = 0
    private var held: Set<Int> = []
    private var chorded: Set<Int> = []
    #if os(iOS)
    private let feedback = UIImpactFeedbackGenerator(style: .light)
    #endif
    private let send: (Int, Bool) -> Void

    /// `send` gets a scan code and whether the key went down.
    init(send: @escaping (Int, Bool) -> Void) {
        self.send = send
    }

    fileprivate func press(_ key: UTMRemoteMacKey) {
        #if os(iOS)
        feedback.impactOccurred()
        #endif
        switch key.role {
        case .modifier:
            if latched.remove(key.scanCode) != nil {
                // tapped again: let it go
                send(key.scanCode, false)
                return
            }
            held.insert(key.scanCode)
            send(key.scanCode, true)
        case .globe:
            send(0x1D, true)
            send(0x39, true)
            send(0x39, false)
            send(0x1D, false)
        case .key:
            chorded.formUnion(held)
            send(key.scanCode, true)
        }
    }

    fileprivate func release(_ key: UTMRemoteMacKey) {
        switch key.role {
        case .modifier:
            guard held.remove(key.scanCode) != nil else {
                return
            }
            if chorded.remove(key.scanCode) != nil {
                send(key.scanCode, false)
            } else {
                latched.insert(key.scanCode)
            }
        case .globe:
            break
        case .key:
            send(key.scanCode, false)
            for scanCode in latched {
                send(scanCode, false)
            }
            latched.removeAll()
        }
    }

    /// Releases every held or latched modifier when the app leaves the foreground or reconnects.
    func reset() {
        let down = held.union(latched)
        held.removeAll()
        latched.removeAll()
        chorded.removeAll()
        resetCount &+= 1
        for scanCode in down {
            send(scanCode, false)
        }
    }
}

/// An on-screen Mac keyboard that sends key presses, so that the Mac's own input sources and
/// shortcuts work: several keys can be held at once, and a modifier can be tapped for the next key.
struct UTMRemoteMacKeyboard: View {
    @ObservedObject var model: UTMRemoteMacKeyboardModel
    let theme: UTMRemoteKeyboardTheme
    let width: CGFloat

    private struct Metrics {
        let gap: CGFloat
        let unit: CGFloat
        let rowHeight: CGFloat
        let functionRowHeight: CGFloat

        init(width: CGFloat) {
            gap = min(max(width / 150, 2), 6)
            // a key w standard keys wide spans w units and the w - 1 gaps it replaces
            unit = (width - (MacKeyboardLayout.rowWidth - 1) * gap) / MacKeyboardLayout.rowWidth
            rowHeight = unit * 0.92
            functionRowHeight = unit * 0.6
        }

        var height: CGFloat {
            functionRowHeight + 5 * rowHeight + 5 * gap
        }

        func width(of key: UTMRemoteMacKey) -> CGFloat {
            key.width * unit + (key.width - 1) * gap
        }
    }

    static func height(forWidth width: CGFloat) -> CGFloat {
        Metrics(width: width).height
    }

    var body: some View {
        let metrics = Metrics(width: width)
        VStack(spacing: metrics.gap) {
            ForEach(Array(MacKeyboardLayout.rows.enumerated()), id: \.offset) { index, row in
                HStack(spacing: metrics.gap) {
                    ForEach(row) { key in
                        button(for: key, size: CGSize(width: metrics.width(of: key), height: index == 0 ? metrics.functionRowHeight : metrics.rowHeight))
                    }
                    if index == MacKeyboardLayout.rows.count - 1 {
                        arrows(metrics)
                    }
                }
            }
        }
        .frame(width: width, height: metrics.height)
    }

    private func button(for key: UTMRemoteMacKey, size: CGSize) -> some View {
        KeyButton(key: key, size: size, theme: theme, model: model)
    }

    /// The inverted T: left and right half height at the bottom, up over down between them.
    private func arrows(_ metrics: Metrics) -> some View {
        let keys = MacKeyboardLayout.arrows
        let half = CGSize(width: metrics.unit, height: (metrics.rowHeight - metrics.gap) / 2)
        return HStack(alignment: .bottom, spacing: metrics.gap) {
            button(for: keys[0], size: half)
            VStack(spacing: metrics.gap) {
                button(for: keys[1], size: half)
                button(for: keys[2], size: half)
            }
            button(for: keys[3], size: half)
        }
        .frame(height: metrics.rowHeight, alignment: .bottom)
    }
}

private struct KeyButton: View {
    let key: UTMRemoteMacKey
    let size: CGSize
    let theme: UTMRemoteKeyboardTheme
    @ObservedObject var model: UTMRemoteMacKeyboardModel
    @State private var isPressed = false

    var body: some View {
        RoundedRectangle(cornerRadius: min(size.width, size.height) * 0.16, style: .continuous)
            .fill(isPressed || model.latched.contains(key.scanCode) ? theme.litKey : theme.key)
            .overlay(alignment: key.alignment) {
                legend.padding(.horizontal, size.height * 0.16)
            }
            .scaleEffect(isPressed ? 0.9 : 1)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !isPressed {
                        isPressed = true
                        model.press(key)
                    }
                }
                .onEnded { _ in
                    // the finger hides the key while it is down: it comes back up slowly enough to be seen
                    withAnimation(.easeIn(duration: 0.25)) {
                        isPressed = false
                    }
                    model.release(key)
                })
            // the keyboard hidden or laid out again under a finger ends no gesture: the key would stay down
            .onDisappear {
                if isPressed {
                    isPressed = false
                    model.release(key)
                }
            }
            .onChange(of: model.resetCount) { _ in
                isPressed = false
            }
    }

    @ViewBuilder
    private var legend: some View {
        Group {
            if let shifted = key.shifted {
                VStack(spacing: 0) {
                    Text(verbatim: shifted)
                    Text(verbatim: key.label)
                }
                .font(.system(size: size.height * 0.28))
            } else if key.label.count == 1 && key.alignment == .center {
                Text(verbatim: key.label)
                    .font(.system(size: size.height * 0.42))
            } else {
                Text(verbatim: key.label)
                    .font(.system(size: size.height * 0.27))
            }
        }
        .foregroundColor(theme.legend)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }
}

/// The lower half of the screen, as on a MacBook: the keyboard, and a trackpad under it.
struct UTMRemoteKeyboardDeck: View {
    @ObservedObject var model: UTMRemoteMacKeyboardModel
    let display: UTMRemoteAppleDisplay
    let theme: UTMRemoteKeyboardTheme

    private static let padding: CGFloat = 12
    private static let minimumTrackpadHeight: CGFloat = 110

    static func minimumHeight(forWidth width: CGFloat) -> CGFloat {
        UTMRemoteMacKeyboard.height(forWidth: width - 2 * padding) + 3 * padding + minimumTrackpadHeight
    }

    /// How wide the trackpad is on a screen `width` wide.
    static func trackpadWidth(forWidth width: CGFloat) -> CGFloat {
        (width - 2 * padding) * 0.62
    }

    var body: some View {
        GeometryReader { geometry in
            let keyboardWidth = geometry.size.width - 2 * Self.padding
            VStack(spacing: Self.padding) {
                UTMRemoteMacKeyboard(model: model, theme: theme, width: keyboardWidth)
                UTMRemoteTrackpad(display: display, theme: theme)
                    .frame(width: Self.trackpadWidth(forWidth: geometry.size.width))
                    .frame(maxHeight: .infinity)
            }
            .padding(Self.padding)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
        }
        .background(theme.deck.ignoresSafeArea(edges: .bottom))
    }
}

/// The keyboard over the picture, where it can be dragged by its handle, with a trackpad to its right where a
/// full-size keyboard has its numeric keypad.
struct UTMRemoteFloatingKeyboard: View {
    @ObservedObject var model: UTMRemoteMacKeyboardModel
    let display: UTMRemoteAppleDisplay
    let theme: UTMRemoteKeyboardTheme
    /// The keyboard's alone: the trackpad, a third as wide, and the margins come on top.
    let keyboardWidth: CGFloat
    /// How wide the picture is on the screen.
    let pictureWidth: CGFloat
    @Binding var offset: CGSize
    @GestureState private var dragged = CGSize.zero

    private static let padding: CGFloat = 8

    var body: some View {
        let trackpadWidth = keyboardWidth / 3
        VStack(spacing: 4) {
            Capsule()
                .fill(Color.secondary)
                .frame(width: 44, height: 5)
                .frame(maxWidth: .infinity, minHeight: 20)
                .contentShape(Rectangle())
                // in the screen's space: in the keyboard's own, which moves with it, the drag jitters
                .gesture(DragGesture(coordinateSpace: .global)
                    .updating($dragged) { value, state, _ in
                        state = value.translation
                    }
                    .onEnded { value in
                        offset.width += value.translation.width
                        offset.height += value.translation.height
                    })
            HStack(spacing: Self.padding) {
                UTMRemoteMacKeyboard(model: model, theme: theme, width: keyboardWidth)
                // narrower than the portrait trackpad, it moves the pointer as that one would under a picture
                // this wide: as far on the screen for as far a finger
                UTMRemoteTrackpad(display: display, theme: theme, travel: UTMRemoteKeyboardDeck.trackpadWidth(forWidth: pictureWidth))
                    .frame(width: trackpadWidth, height: UTMRemoteMacKeyboard.height(forWidth: keyboardWidth))
            }
        }
        .padding([.horizontal, .bottom], Self.padding)
        .frame(width: keyboardWidth + trackpadWidth + 3 * Self.padding)
        .background(theme.deck.opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(radius: 10)
        .offset(x: offset.width + dragged.width, y: offset.height + dragged.height)
    }
}

/// A trackpad: the pointer moves by how far the finger does, from where it is.
struct UTMRemoteTrackpad: UIViewRepresentable {
    let display: UTMRemoteAppleDisplay
    let theme: UTMRemoteKeyboardTheme
    /// How far a finger goes to move the pointer about across the picture, if not across the trackpad.
    var travel: CGFloat?

    func makeUIView(context: Context) -> RemoteTrackpadView {
        RemoteTrackpadView(display: display)
    }

    func updateUIView(_ view: RemoteTrackpadView, context: Context) {
        view.backgroundColor = theme.trackpad
        view.travel = travel
    }
}

/// One finger moves the pointer and a tap clicks; two fingers tap for a right click and scroll;
/// holding a finger still, then moving it, drags; three or more fingers swipe as on a Mac trackpad.
final class RemoteTrackpadView: UIView {
    /// How far a finger goes to move the pointer about across the picture, if not across the trackpad.
    var travel: CGFloat?
    private let display: UTMRemoteAppleDisplay
    private var dragLocation: CGPoint?
    /// A gesture of three fingers or more: how many, and how far apart at its start and now.
    private var multiFinger: (fingers: Int, startSpread: CGFloat, spread: CGFloat)?
    #if os(iOS)
    private let feedback = UIImpactFeedbackGenerator(style: .medium)
    #endif

    private static let control = 0x1D
    private static let upArrow = 0xE048
    private static let downArrow = 0xE050
    private static let leftArrow = 0xE04B
    private static let rightArrow = 0xE04D
    private static let f11 = 0x57

    init(display: UTMRemoteAppleDisplay) {
        self.display = display
        super.init(frame: .zero)
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        isMultipleTouchEnabled = true
        let move = UIPanGestureRecognizer(target: self, action: #selector(moved(_:)))
        move.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        let swipe = UIPanGestureRecognizer(target: self, action: #selector(swiped(_:)))
        swipe.minimumNumberOfTouches = 3
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped(_:)))
        rightTap.numberOfTouchesRequired = 2
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.4
        press.allowableMovement = 6
        move.require(toFail: press)
        for recognizer in [move, scroll, swipe, tap, rightTap, press] {
            addGestureRecognizer(recognizer)
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    /// Finger movement as pointer movement in 0...1 of the frame: going `travel`, or across the
    /// trackpad, moves the pointer about across the picture, and further for a quick flick.
    private func delta(_ translation: CGPoint, speed: CGFloat) -> CGVector {
        let gain = 1.2 + min(speed / 1500, 1.5)
        let width = max(travel ?? bounds.width, 1)
        let size = display.size
        let aspect = size.width > 0 && size.height > 0 ? size.width / size.height : 1.6
        return CGVector(dx: translation.x * gain / width, dy: translation.y * gain * aspect / width)
    }

    @objc private func moved(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        let velocity = recognizer.velocity(in: self)
        display.movePointer(by: delta(translation, speed: hypot(velocity.x, velocity.y)), buttons: 0)
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        // as on the picture: the content follows the fingers in a guest with natural scrolling
        display.scroll(deltaX: -Double(translation.x), deltaY: -Double(translation.y))
    }

    /// Three or more fingers do what they do on a Mac trackpad, through the shortcuts macOS has for
    /// the same: up shows Mission Control and down the app's windows, left and right move between
    /// spaces, and spreading four or five fingers shows the desktop.
    @objc private func swiped(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            let spread = spread(of: recognizer)
            multiFinger = (recognizer.numberOfTouches, spread, spread)
        case .changed:
            guard var gesture = multiFinger else {
                return
            }
            let fingers = recognizer.numberOfTouches
            if fingers > gesture.fingers {
                // a finger that lands late moves the spread: measure from here
                gesture = (fingers, spread(of: recognizer), spread(of: recognizer))
            } else if fingers == gesture.fingers {
                gesture.spread = spread(of: recognizer)
            }
            multiFinger = gesture
        case .ended:
            guard let gesture = multiFinger else {
                return
            }
            multiFinger = nil
            let translation = recognizer.translation(in: self)
            if gesture.fingers >= 4 && gesture.startSpread > 0 && gesture.spread / gesture.startSpread > 1.35 {
                pressShortcut([Self.f11])
            } else if max(abs(translation.x), abs(translation.y)) > 50 {
                if abs(translation.y) > abs(translation.x) {
                    pressShortcut([Self.control, translation.y < 0 ? Self.upArrow : Self.downArrow])
                } else {
                    // the spaces follow the fingers: a swipe to the left brings the next one
                    pressShortcut([Self.control, translation.x < 0 ? Self.rightArrow : Self.leftArrow])
                }
            }
        default:
            multiFinger = nil
        }
    }

    /// How far the fingers are from their middle, on average.
    private func spread(of recognizer: UIGestureRecognizer) -> CGFloat {
        let count = recognizer.numberOfTouches
        guard count > 1 else {
            return 0
        }
        let points = (0..<count).map { recognizer.location(ofTouch: $0, in: self) }
        let center = CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(count), y: points.map(\.y).reduce(0, +) / CGFloat(count))
        return points.map { hypot($0.x - center.x, $0.y - center.y) }.reduce(0, +) / CGFloat(count)
    }

    private func pressShortcut(_ scanCodes: [Int]) {
        #if os(iOS)
        feedback.impactOccurred()
        #endif
        for scanCode in scanCodes {
            display.key(scanCode, isDown: true)
        }
        for scanCode in scanCodes.reversed() {
            display.key(scanCode, isDown: false)
        }
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: display.pointer.value, button: 1)
    }

    @objc private func rightTapped(_ recognizer: UITapGestureRecognizer) {
        display.click(at: display.pointer.value, button: 2)
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        let location = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            #if os(iOS)
            feedback.impactOccurred()
            #endif
            dragLocation = location
            display.movePointer(by: .zero, buttons: 1)
        case .changed:
            let last = dragLocation ?? location
            dragLocation = location
            display.movePointer(by: delta(CGPoint(x: location.x - last.x, y: location.y - last.y), speed: 0), buttons: 1)
        default:
            dragLocation = nil
            display.movePointer(by: .zero, buttons: 0)
        }
    }
}
