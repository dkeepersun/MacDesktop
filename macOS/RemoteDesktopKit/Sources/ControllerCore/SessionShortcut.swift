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
