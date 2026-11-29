import CoreGraphics
import RemoteCore

public enum SessionShortcut: CaseIterable {
    case appSwitcher, spotlight, inputSource, forceQuit, lockScreen, captureScreen, captureSelection

    public var keyCombinationLabel: String {
        let (modifiers, key) = chord
        return (modifiers + [key]).map { key in
            switch key.code {
            case "MetaLeft", "MetaRight": "⌘"
            case "AltLeft", "AltRight": "⌥"
            case "ControlLeft", "ControlRight": "⌃"
            case "ShiftLeft", "ShiftRight": "⇧"
            case "Escape": "Esc"
            case let code where code.hasPrefix("Key"): String(code.dropFirst(3))
            case let code where code.hasPrefix("Digit"): String(code.dropFirst(5))
            default: key.code
            }
        }.joined()
    }

    /// Whether a chord is one of the macOS shortcuts the settings can keep on the controller.
    static func isSystemShortcut(_ modifiers: KeyChord.Modifiers, _ key: PhysicalKey) -> Bool {
        allCases.contains { shortcut in
            let (chordModifiers, chordKey) = shortcut.chord
            let flags = chordModifiers.reduce(into: CGEventFlags()) { flags, modifier in
                if let matching = KeyboardModifier.matching(modifier) { flags.formUnion(matching.flags) }
            }
            return chordKey == key && KeyChord.Modifiers(flags: flags) == modifiers
        }
    }

    public static var systemShortcutLabels: String {
        allCases.map(\.keyCombinationLabel).joined(separator: "、")
    }

    var chord: (modifiers: [PhysicalKey], key: PhysicalKey) {
        switch self {
        case .appSwitcher: (["MetaLeft"], "Tab")
        case .spotlight: (["MetaLeft"], "Space")
        case .inputSource: (["ControlLeft"], "Space")
        case .forceQuit: (["MetaLeft", "AltLeft"], "Escape")
        case .lockScreen: (["ControlLeft", "MetaLeft"], "KeyQ")
        case .captureScreen: (["MetaLeft", "ShiftLeft"], "Digit3")
        case .captureSelection: (["MetaLeft", "ShiftLeft"], "Digit4")
        }
    }
}
