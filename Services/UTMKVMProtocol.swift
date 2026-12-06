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

import Foundation

/// Commands of the serial protocol of a USB KVM such as the NanoKVM-USB, which is the one of the CH9329 keyboard and
/// mouse chip.
enum UTMKVMCommand: UInt8 {
    case getInfo = 0x01
    case sendKeyboard = 0x02
    case sendAbsolutePointer = 0x04
}

/// A packet of the serial protocol, in either direction.
///
/// A packet is `57 AB`, an address, a command, the length of the payload, the payload and a checksum, which is the
/// low byte of the sum of every byte before it. The device answers a command with the command ORed with `0x80`.
struct UTMKVMPacket: Equatable {
    static let header: [UInt8] = [0x57, 0xab]

    /// Set in the command of a reply.
    static let replyFlag: UInt8 = 0x80

    /// The protocol does not allow a longer payload.
    static let maxPayloadCount = 64

    var address: UInt8
    var command: UInt8
    var payload: [UInt8]

    init(command: UInt8, payload: [UInt8] = [], address: UInt8 = 0) {
        self.address = address
        self.command = command
        self.payload = payload
    }

    init(command: UTMKVMCommand, payload: [UInt8] = []) {
        self.init(command: command.rawValue, payload: payload)
    }

    var bytes: [UInt8] {
        var bytes = Self.header + [address, command, UInt8(payload.count)] + payload
        bytes.append(Self.checksum(of: bytes))
        return bytes
    }

    static func checksum<Bytes: Sequence>(of bytes: Bytes) -> UInt8 where Bytes.Element == UInt8 {
        bytes.reduce(0, &+)
    }

    /// True if this is the device's reply to `command`.
    func isReply(to command: UTMKVMCommand) -> Bool {
        self.command == command.rawValue | Self.replyFlag
    }
}

extension UTMKVMPacket {
    static var getInfo: Self {
        .init(command: .getInfo)
    }

    static func keyboard(_ report: UTMKVMKeyboardReport) -> Self {
        .init(command: .sendKeyboard, payload: report.bytes)
    }

    static func pointer(_ report: UTMKVMPointerReport) -> Self {
        .init(command: .sendAbsolutePointer, payload: report.bytes)
    }
}

/// Splits the bytes read from the device into packets.
///
/// Bytes that do not form a packet with a valid checksum are skipped until the next header.
struct UTMKVMPacketParser {
    /// A device that only sends noise cannot grow the buffer past this.
    private static let maxBufferCount = 4096

    private var buffer: [UInt8] = []

    mutating func append<Bytes: Sequence>(_ bytes: Bytes) -> [UTMKVMPacket] where Bytes.Element == UInt8 {
        buffer.append(contentsOf: bytes)
        var packets: [UTMKVMPacket] = []
        while let start = headerIndex() {
            buffer.removeFirst(start)
            // header, address, command and length
            guard buffer.count >= 5 else {
                break
            }
            let length = Int(buffer[4])
            guard length <= UTMKVMPacket.maxPayloadCount else {
                buffer.removeFirst()
                continue
            }
            let count = 5 + length + 1
            guard buffer.count >= count else {
                break
            }
            if UTMKVMPacket.checksum(of: buffer[0..<count-1]) == buffer[count-1] {
                packets.append(UTMKVMPacket(command: buffer[3], payload: Array(buffer[5..<count-1]), address: buffer[2]))
                buffer.removeFirst(count)
            } else {
                buffer.removeFirst()
            }
        }
        if buffer.count > Self.maxBufferCount {
            buffer.removeAll()
        }
        return packets
    }

    /// Index of the first header, dropping everything when there is none except a byte that can start one.
    private mutating func headerIndex() -> Int? {
        let header = UTMKVMPacket.header
        var index = 0
        while index + 1 < buffer.count {
            if buffer[index] == header[0] && buffer[index + 1] == header[1] {
                return index
            }
            index += 1
        }
        if buffer.last == header[0] {
            buffer = [header[0]]
        } else {
            buffer.removeAll()
        }
        return nil
    }
}

/// The device's answer to `getInfo`.
struct UTMKVMDeviceInfo: Equatable {
    /// Version of the keyboard and mouse chip, such as "1.0".
    var version: String
    /// The target computer has set up the keyboard and mouse.
    var isTargetConnected: Bool
    var isNumLockOn: Bool
    var isCapsLockOn: Bool
    var isScrollLockOn: Bool

    init?(payload: [UInt8]) {
        guard payload.count >= 3, payload[0] >= 0x30 else {
            return nil
        }
        let version = payload[0] - 0x30
        self.version = "\(1 + version / 10).\(version % 10)"
        isTargetConnected = payload[1] != 0
        isNumLockOn = payload[2] & (1 << 0) != 0
        isCapsLockOn = payload[2] & (1 << 1) != 0
        isScrollLockOn = payload[2] & (1 << 2) != 0
    }
}

/// Keys held on the target's keyboard, as a USB boot keyboard report.
struct UTMKVMKeyboardReport: Equatable {
    /// A boot keyboard reports at most this many keys besides the modifiers.
    static let maxKeyCount = 6

    /// Bits of the modifier keys, usages `0xE0` (left Control) to `0xE7` (right GUI).
    private(set) var modifiers: UInt8 = 0

    /// Usages of the other keys, in the order they were pressed.
    private(set) var keys: [UInt8] = []

    var isEmpty: Bool {
        modifiers == 0 && keys.isEmpty
    }

    var bytes: [UInt8] {
        [modifiers, 0] + keys + [UInt8](repeating: 0, count: Self.maxKeyCount - keys.count)
    }

    /// Presses a key by its USB usage.
    /// - Returns: True if the report changed
    @discardableResult mutating func press(_ usage: UInt8) -> Bool {
        if let bit = Self.modifierBit(for: usage) {
            let old = modifiers
            modifiers |= bit
            return modifiers != old
        }
        // a seventh key is dropped, the way a boot keyboard drops it
        guard usage != 0, !keys.contains(usage), keys.count < Self.maxKeyCount else {
            return false
        }
        keys.append(usage)
        return true
    }

    /// Releases a key by its USB usage.
    /// - Returns: True if the report changed
    @discardableResult mutating func release(_ usage: UInt8) -> Bool {
        if let bit = Self.modifierBit(for: usage) {
            let old = modifiers
            modifiers &= ~bit
            return modifiers != old
        }
        guard let index = keys.firstIndex(of: usage) else {
            return false
        }
        keys.remove(at: index)
        return true
    }

    /// Releases every key that is not a modifier.
    /// - Returns: True if the report changed
    @discardableResult mutating func releaseKeys() -> Bool {
        defer {
            keys.removeAll()
        }
        return !keys.isEmpty
    }

    /// Releases every key.
    /// - Returns: True if the report changed
    @discardableResult mutating func releaseAll() -> Bool {
        defer {
            modifiers = 0
            keys.removeAll()
        }
        return !isEmpty
    }

    static func modifierBit(for usage: UInt8) -> UInt8? {
        guard (0xe0...0xe7).contains(usage) else {
            return nil
        }
        return 1 << (usage - 0xe0)
    }
}

/// Buttons and position of the target's absolute pointer.
struct UTMKVMPointerReport: Equatable {
    /// Largest coordinate, at the right or bottom edge.
    static let maxCoordinate: UInt16 = 4095

    /// Bits of the buttons pressed: left, right, middle, back and forward.
    var buttons: UInt8 = 0
    var x: UInt16 = 0
    var y: UInt16 = 0
    /// Wheel steps, positive away from the user.
    var wheel: Int8 = 0

    var bytes: [UInt8] {
        // the first byte selects the absolute report of the chip
        [0x02, buttons, UInt8(x & 0xff), UInt8(x >> 8), UInt8(y & 0xff), UInt8(y >> 8), UInt8(bitPattern: wheel)]
    }

    /// Coordinate of a fraction of the width or height, which is clamped to 0...1.
    static func coordinate(_ fraction: Double) -> UInt16 {
        guard fraction.isFinite else {
            return 0
        }
        return UInt16((min(max(fraction, 0), 1) * Double(maxCoordinate)).rounded())
    }

    /// Bit of a mouse button by its number, as `NSEvent.buttonNumber` counts them.
    static func buttonBit(for buttonNumber: Int) -> UInt8? {
        switch buttonNumber {
        case 0: return 1 << 0 // left
        case 1: return 1 << 1 // right
        case 2: return 1 << 2 // middle
        case 3: return 1 << 3 // back
        case 4: return 1 << 4 // forward
        default: return nil
        }
    }
}
