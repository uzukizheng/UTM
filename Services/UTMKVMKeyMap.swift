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

import Carbon.HIToolbox

/// USB usages (keyboard page) of the keys of a Mac keyboard.
enum UTMKVMKeyMap {
    static let leftControl: UInt8 = 0xe0
    static let leftShift: UInt8 = 0xe1
    static let leftAlt: UInt8 = 0xe2
    static let leftGUI: UInt8 = 0xe3
    static let rightControl: UInt8 = 0xe4
    static let rightShift: UInt8 = 0xe5
    static let rightAlt: UInt8 = 0xe6
    static let rightGUI: UInt8 = 0xe7
    static let capsLock: UInt8 = 0x39

    /// The USB usage of a key by its macOS virtual key code (`kVK_*`), or nil if it has none, such as Fn.
    ///
    /// Command is the GUI (Windows) key and Option is Alt. The Help key of older Mac keyboards is where a PC
    /// keyboard has Insert.
    static func usage(forKeyCode keyCode: UInt16) -> UInt8? {
        usages[Int(keyCode)]
    }

    private static let usages: [Int: UInt8] = [
        kVK_ANSI_A: 0x04,
        kVK_ANSI_B: 0x05,
        kVK_ANSI_C: 0x06,
        kVK_ANSI_D: 0x07,
        kVK_ANSI_E: 0x08,
        kVK_ANSI_F: 0x09,
        kVK_ANSI_G: 0x0a,
        kVK_ANSI_H: 0x0b,
        kVK_ANSI_I: 0x0c,
        kVK_ANSI_J: 0x0d,
        kVK_ANSI_K: 0x0e,
        kVK_ANSI_L: 0x0f,
        kVK_ANSI_M: 0x10,
        kVK_ANSI_N: 0x11,
        kVK_ANSI_O: 0x12,
        kVK_ANSI_P: 0x13,
        kVK_ANSI_Q: 0x14,
        kVK_ANSI_R: 0x15,
        kVK_ANSI_S: 0x16,
        kVK_ANSI_T: 0x17,
        kVK_ANSI_U: 0x18,
        kVK_ANSI_V: 0x19,
        kVK_ANSI_W: 0x1a,
        kVK_ANSI_X: 0x1b,
        kVK_ANSI_Y: 0x1c,
        kVK_ANSI_Z: 0x1d,
        kVK_ANSI_1: 0x1e,
        kVK_ANSI_2: 0x1f,
        kVK_ANSI_3: 0x20,
        kVK_ANSI_4: 0x21,
        kVK_ANSI_5: 0x22,
        kVK_ANSI_6: 0x23,
        kVK_ANSI_7: 0x24,
        kVK_ANSI_8: 0x25,
        kVK_ANSI_9: 0x26,
        kVK_ANSI_0: 0x27,
        kVK_Return: 0x28,
        kVK_Escape: 0x29,
        kVK_Delete: 0x2a,
        kVK_Tab: 0x2b,
        kVK_Space: 0x2c,
        kVK_ANSI_Minus: 0x2d,
        kVK_ANSI_Equal: 0x2e,
        kVK_ANSI_LeftBracket: 0x2f,
        kVK_ANSI_RightBracket: 0x30,
        kVK_ANSI_Backslash: 0x31,
        kVK_ANSI_Semicolon: 0x33,
        kVK_ANSI_Quote: 0x34,
        kVK_ANSI_Grave: 0x35,
        kVK_ANSI_Comma: 0x36,
        kVK_ANSI_Period: 0x37,
        kVK_ANSI_Slash: 0x38,
        kVK_CapsLock: 0x39,
        kVK_F1: 0x3a,
        kVK_F2: 0x3b,
        kVK_F3: 0x3c,
        kVK_F4: 0x3d,
        kVK_F5: 0x3e,
        kVK_F6: 0x3f,
        kVK_F7: 0x40,
        kVK_F8: 0x41,
        kVK_F9: 0x42,
        kVK_F10: 0x43,
        kVK_F11: 0x44,
        kVK_F12: 0x45,
        kVK_Help: 0x49,
        kVK_Home: 0x4a,
        kVK_PageUp: 0x4b,
        kVK_ForwardDelete: 0x4c,
        kVK_End: 0x4d,
        kVK_PageDown: 0x4e,
        kVK_RightArrow: 0x4f,
        kVK_LeftArrow: 0x50,
        kVK_DownArrow: 0x51,
        kVK_UpArrow: 0x52,
        kVK_ANSI_KeypadClear: 0x53,
        kVK_ANSI_KeypadDivide: 0x54,
        kVK_ANSI_KeypadMultiply: 0x55,
        kVK_ANSI_KeypadMinus: 0x56,
        kVK_ANSI_KeypadPlus: 0x57,
        kVK_ANSI_KeypadEnter: 0x58,
        kVK_ANSI_Keypad1: 0x59,
        kVK_ANSI_Keypad2: 0x5a,
        kVK_ANSI_Keypad3: 0x5b,
        kVK_ANSI_Keypad4: 0x5c,
        kVK_ANSI_Keypad5: 0x5d,
        kVK_ANSI_Keypad6: 0x5e,
        kVK_ANSI_Keypad7: 0x5f,
        kVK_ANSI_Keypad8: 0x60,
        kVK_ANSI_Keypad9: 0x61,
        kVK_ANSI_Keypad0: 0x62,
        kVK_ANSI_KeypadDecimal: 0x63,
        kVK_ISO_Section: 0x64,
        kVK_ContextualMenu: 0x65,
        kVK_ANSI_KeypadEquals: 0x67,
        kVK_F13: 0x68,
        kVK_F14: 0x69,
        kVK_F15: 0x6a,
        kVK_F16: 0x6b,
        kVK_F17: 0x6c,
        kVK_F18: 0x6d,
        kVK_F19: 0x6e,
        kVK_F20: 0x6f,
        kVK_Mute: 0x7f,
        kVK_VolumeUp: 0x80,
        kVK_VolumeDown: 0x81,
        kVK_JIS_KeypadComma: 0x85,
        kVK_JIS_Underscore: 0x87,
        kVK_JIS_Yen: 0x89,
        kVK_JIS_Kana: 0x90,
        kVK_JIS_Eisu: 0x91,
        kVK_Control: leftControl,
        kVK_Shift: leftShift,
        kVK_Option: leftAlt,
        kVK_Command: leftGUI,
        kVK_RightControl: rightControl,
        kVK_RightShift: rightShift,
        kVK_RightOption: rightAlt,
        kVK_RightCommand: rightGUI,
    ]
}
