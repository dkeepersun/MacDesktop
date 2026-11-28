import RemoteCore

public enum SessionShortcut: CaseIterable {
    case appSwitcher, spotlight, inputSource, forceQuit, lockScreen, captureScreen, captureSelection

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
