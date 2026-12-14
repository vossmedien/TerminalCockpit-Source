import SwiftUI

struct CockpitShortcutModifiers: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    static let command = Self(rawValue: 1 << 0)
    static let option = Self(rawValue: 1 << 1)
    static let shift = Self(rawValue: 1 << 2)
    static let control = Self(rawValue: 1 << 3)

    var eventModifiers: EventModifiers {
        var result: EventModifiers = []
        if contains(.command) {
            result.insert(.command)
        }
        if contains(.option) {
            result.insert(.option)
        }
        if contains(.shift) {
            result.insert(.shift)
        }
        if contains(.control) {
            result.insert(.control)
        }
        return result
    }

    var displayPrefix: String {
        var result = ""
        if contains(.control) {
            result += "⌃"
        }
        if contains(.option) {
            result += "⌥"
        }
        if contains(.shift) {
            result += "⇧"
        }
        if contains(.command) {
            result += "⌘"
        }
        return result
    }
}

struct CockpitShortcut: Hashable, Sendable {
    /// The Backspace key, as SwiftUI's `KeyEquivalent.delete` spells it.
    static let deleteKey: Character = "\u{8}"

    let key: Character
    let modifiers: CockpitShortcutModifiers

    var keyEquivalent: KeyEquivalent {
        KeyEquivalent(key)
    }

    var displayName: String {
        modifiers.displayPrefix + (key == Self.deleteKey ? "⌫" : String(key).uppercased())
    }

    var collisionKey: String {
        "\(modifiers.rawValue):\(String(key).lowercased())"
    }
}
