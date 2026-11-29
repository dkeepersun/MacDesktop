import CoreGraphics
import Foundation
import RemoteCore

/// A key combination: held modifiers plus one physical, non-modifier key (a W3C `code` value).
public struct KeyChord: Codable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let control = Modifiers(rawValue: 1 << 0)
        public static let option = Modifiers(rawValue: 1 << 1)
        public static let shift = Modifiers(rawValue: 1 << 2)
        public static let command = Modifiers(rawValue: 1 << 3)

        /// The order in which macOS labels and the engine presses modifiers.
        public static let ordered: [(modifier: Modifiers, symbol: String, key: PhysicalKey)] = [
            (.control, "⌃", "ControlLeft"), (.option, "⌥", "AltLeft"),
            (.shift, "⇧", "ShiftLeft"), (.command, "⌘", "MetaLeft"),
        ]

        init(flags: CGEventFlags) {
            self = []
            if flags.contains(.maskControl) { insert(.control) }
            if flags.contains(.maskAlternate) { insert(.option) }
            if flags.contains(.maskShift) { insert(.shift) }
            if flags.contains(.maskCommand) { insert(.command) }
        }
    }

    public var modifiers: Modifiers
    public var key: String

    public init(_ modifiers: Modifiers = [], _ key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    public var label: String {
        Modifiers.ordered.filter { modifiers.contains($0.modifier) }.map(\.symbol).joined() + Self.keyLabel(key)
    }

    var modifierKeys: [PhysicalKey] {
        Modifiers.ordered.filter { modifiers.contains($0.modifier) }.map(\.key)
    }

    /// Non-modifier keys the settings window offers, in keyboard order.
    public static let selectableKeys: [String] = (
        (UnicodeScalar("A").value...UnicodeScalar("Z").value).map { "Key\(Character(UnicodeScalar($0)!))" }
            + (0...9).map { "Digit\($0)" }
            + ["Escape", "Tab", "Space", "Enter", "Backspace", "Delete",
               "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End", "PageUp", "PageDown",
               "Minus", "Equal", "BracketLeft", "BracketRight", "Backslash", "Semicolon", "Quote",
               "Comma", "Period", "Slash", "Backquote"]
            + (1...20).map { "F\($0)" }
    )

    public static func keyLabel(_ code: String) -> String {
        switch code {
        case "Escape": "Esc"
        case "Tab": "⇥"
        case "Space": "空格"
        case "Enter": "↩"
        case "Backspace": "⌫"
        case "Delete": "⌦"
        case "ArrowLeft": "←"
        case "ArrowRight": "→"
        case "ArrowUp": "↑"
        case "ArrowDown": "↓"
        case "Home": "↖"
        case "End": "↘"
        case "PageUp": "⇞"
        case "PageDown": "⇟"
        case "Minus": "-"
        case "Equal": "="
        case "BracketLeft": "["
        case "BracketRight": "]"
        case "Backslash": "\\"
        case "Semicolon": ";"
        case "Quote": "'"
        case "Comma": ","
        case "Period": "."
        case "Slash": "/"
        case "Backquote": "`"
        case let code where code.hasPrefix("Key"): String(code.dropFirst(3))
        case let code where code.hasPrefix("Digit"): String(code.dropFirst(5))
        default: code
        }
    }
}

/// One row of the key mapping table: a local chord the controller replaces before sending it to the host.
public struct KeyRemap: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var isEnabled: Bool
    public var local: KeyChord
    public var remote: KeyChord

    public init(id: UUID = UUID(), isEnabled: Bool = true, local: KeyChord, remote: KeyChord) {
        self.id = id
        self.isEnabled = isEnabled
        self.local = local
        self.remote = remote
    }
}
