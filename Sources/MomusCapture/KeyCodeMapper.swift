// Sources/MomusCapture/KeyCodeMapper.swift
import CoreGraphics
import Foundation

/// Pure coordinate & Web `KeyboardEvent` -> macOS `CGKeyCode` / `CGEventFlags` mappers.
enum CoordinateMapper {
    /// Maps normalized `(x, y)` in `[0.0, 1.0]` to global display coordinates inside `windowFrame`.
    static func mapNormalized(x: Double, y: Double, in windowFrame: CGRect) -> CGPoint {
        let cx = min(max(x.isFinite ? x : 0.0, 0.0), 1.0)
        let cy = min(max(y.isFinite ? y : 0.0, 0.0), 1.0)
        return CGPoint(
            x: windowFrame.origin.x + cx * windowFrame.width,
            y: windowFrame.origin.y + cy * windowFrame.height
        )
    }
}

enum KeyCodeMapper {
    // macOS Carbon/HIToolbox virtual key codes (US ANSI layout)
    static let kVKReturn: CGKeyCode = 0x24
    static let kVKTab: CGKeyCode = 0x30
    static let kVKSpace: CGKeyCode = 0x31
    static let kVKDelete: CGKeyCode = 0x33       // Backspace
    static let kVKEscape: CGKeyCode = 0x35
    static let kVKCommand: CGKeyCode = 0x37
    static let kVKShift: CGKeyCode = 0x38
    static let kVKCapsLock: CGKeyCode = 0x39
    static let kVKOption: CGKeyCode = 0x3A
    static let kVKControl: CGKeyCode = 0x3B
    static let kVKRightCommand: CGKeyCode = 0x36
    static let kVKRightShift: CGKeyCode = 0x3C
    static let kVKRightOption: CGKeyCode = 0x3D
    static let kVKRightControl: CGKeyCode = 0x3E
    static let kVKForwardDelete: CGKeyCode = 0x75
    static let kVKHome: CGKeyCode = 0x73
    static let kVKEnd: CGKeyCode = 0x77
    static let kVKPageUp: CGKeyCode = 0x74
    static let kVKPageDown: CGKeyCode = 0x79
    static let kVKLeftArrow: CGKeyCode = 0x7B
    static let kVKRightArrow: CGKeyCode = 0x7C
    static let kVKDownArrow: CGKeyCode = 0x7D
    static let kVKUpArrow: CGKeyCode = 0x7E

    // Simulator shortcut keys
    static let kVKANSI_H: CGKeyCode = 0x04
    static let kVKANSI_L: CGKeyCode = 0x25
    static let kVKANSI_Z: CGKeyCode = 0x06

    private static let codeToKeyCode: [String: CGKeyCode] = [
        // Letters
        "KeyA": 0x00, "KeyS": 0x01, "KeyD": 0x02, "KeyF": 0x03,
        "KeyH": 0x04, "KeyG": 0x05, "KeyZ": 0x06, "KeyX": 0x07,
        "KeyC": 0x08, "KeyV": 0x09, "KeyB": 0x0B, "KeyQ": 0x0C,
        "KeyW": 0x0D, "KeyE": 0x0E, "KeyR": 0x0F, "KeyY": 0x10,
        "KeyT": 0x11, "KeyO": 0x1F, "KeyU": 0x20, "KeyI": 0x22,
        "KeyP": 0x23, "KeyL": 0x25, "KeyJ": 0x26, "KeyK": 0x28,
        "KeyN": 0x2D, "KeyM": 0x2E,

        // Top-row digits
        "Digit1": 0x12, "Digit2": 0x13, "Digit3": 0x14, "Digit4": 0x15,
        "Digit6": 0x16, "Digit5": 0x17, "Digit9": 0x19, "Digit7": 0x1A,
        "Digit8": 0x1C, "Digit0": 0x1D,

        // Punctuation
        "Equal": 0x18,
        "Minus": 0x1B,
        "BracketRight": 0x1E,
        "BracketLeft": 0x21,
        "Quote": 0x27,
        "Semicolon": 0x29,
        "Backslash": 0x2A,
        "Comma": 0x2B,
        "Slash": 0x2C,
        "Period": 0x2F,
        "Backquote": 0x32,

        // Control & Navigation
        "Enter": kVKReturn,
        "NumpadEnter": 0x4C,
        "Tab": kVKTab,
        "Space": kVKSpace,
        "Backspace": kVKDelete,
        "Escape": kVKEscape,
        "Delete": kVKForwardDelete,
        "Home": kVKHome,
        "End": kVKEnd,
        "PageUp": kVKPageUp,
        "PageDown": kVKPageDown,
        "ArrowLeft": kVKLeftArrow,
        "ArrowRight": kVKRightArrow,
        "ArrowDown": kVKDownArrow,
        "ArrowUp": kVKUpArrow,
        "CapsLock": kVKCapsLock,

        // Modifiers
        "MetaLeft": kVKCommand,
        "OSLeft": kVKCommand,
        "MetaRight": kVKRightCommand,
        "OSRight": kVKRightCommand,
        "ShiftLeft": kVKShift,
        "ShiftRight": kVKRightShift,
        "AltLeft": kVKOption,
        "AltRight": kVKRightOption,
        "ControlLeft": kVKControl,
        "ControlRight": kVKRightControl,

        // Function keys
        "F1": 0x7A, "F2": 0x78, "F3": 0x63, "F4": 0x76,
        "F5": 0x60, "F6": 0x61, "F7": 0x62, "F8": 0x64,
        "F9": 0x65, "F10": 0x6D, "F11": 0x67, "F12": 0x6F,
        "F13": 0x69, "F14": 0x6B, "F15": 0x71, "F16": 0x6A,
        "F17": 0x40, "F18": 0x4F, "F19": 0x50, "F20": 0x5A,

        // Numpad
        "NumpadDecimal": 0x41,
        "NumpadMultiply": 0x43,
        "NumpadAdd": 0x45,
        "NumpadDivide": 0x4B,
        "NumpadSubtract": 0x4E,
        "NumpadEqual": 0x51,
        "Numpad0": 0x52, "Numpad1": 0x53, "Numpad2": 0x54, "Numpad3": 0x55,
        "Numpad4": 0x56, "Numpad5": 0x57, "Numpad6": 0x58, "Numpad7": 0x59,
        "Numpad8": 0x5B, "Numpad9": 0x5C,
    ]

    private static let keyNameToKeyCode: [String: CGKeyCode] = [
        "enter": kVKReturn,
        "return": kVKReturn,
        "tab": kVKTab,
        " ": kVKSpace,
        "space": kVKSpace,
        "spacebar": kVKSpace,
        "backspace": kVKDelete,
        "escape": kVKEscape,
        "esc": kVKEscape,
        "delete": kVKForwardDelete,
        "home": kVKHome,
        "end": kVKEnd,
        "pageup": kVKPageUp,
        "pagedown": kVKPageDown,
        "arrowleft": kVKLeftArrow,
        "left": kVKLeftArrow,
        "arrowright": kVKRightArrow,
        "right": kVKRightArrow,
        "arrowup": kVKUpArrow,
        "up": kVKUpArrow,
        "arrowdown": kVKDownArrow,
        "down": kVKDownArrow,
        "meta": kVKCommand,
        "command": kVKCommand,
        "shift": kVKShift,
        "alt": kVKOption,
        "option": kVKOption,
        "control": kVKControl,
        "ctrl": kVKControl,
        "capslock": kVKCapsLock,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76,
        "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64,
        "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
        // Single-char ASCII fallbacks
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03,
        "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C,
        "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "o": 0x1F, "u": 0x20, "i": 0x22,
        "p": 0x23, "l": 0x25, "j": 0x26, "k": 0x28,
        "n": 0x2D, "m": 0x2E,
        "1": 0x12, "!": 0x12,
        "2": 0x13, "@": 0x13,
        "3": 0x14, "#": 0x14,
        "4": 0x15, "$": 0x15,
        "5": 0x17, "%": 0x17,
        "6": 0x16, "^": 0x16,
        "7": 0x1A, "&": 0x1A,
        "8": 0x1C, "*": 0x1C,
        "9": 0x19, "(": 0x19,
        "0": 0x1D, ")": 0x1D,
        "-": 0x1B, "_": 0x1B,
        "=": 0x18, "+": 0x18,
        "[": 0x21, "{": 0x21,
        "]": 0x1E, "}": 0x1E,
        "\\": 0x2A, "|": 0x2A,
        ";": 0x29, ":": 0x29,
        "'": 0x27, "\"": 0x27,
        "`": 0x32, "~": 0x32,
        ",": 0x2B, "<": 0x2B,
        ".": 0x2F, ">": 0x2F,
        "/": 0x2C, "?": 0x2C,
    ]

    static func virtualKeyCode(code: String?, key: String?, explicitKeyCode: UInt16? = nil) -> CGKeyCode? {
        if let explicitKeyCode {
            return CGKeyCode(explicitKeyCode)
        }
        if let code, let mapped = codeToKeyCode[code] {
            return mapped
        }
        if let key {
            if let mapped = codeToKeyCode[key] {
                return mapped
            }
            if let mapped = keyNameToKeyCode[key.lowercased()] {
                return mapped
            }
        }
        return nil
    }

    static func eventFlags(from modifiers: [String]?) -> CGEventFlags {
        guard let modifiers else { return [] }
        var flags: CGEventFlags = []
        for raw in modifiers {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "meta", "cmd", "command", "super":
                flags.insert(.maskCommand)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "alt", "option", "opt":
                flags.insert(.maskAlternate)
            case "shift":
                flags.insert(.maskShift)
            default:
                break
            }
        }
        return flags
    }
}
