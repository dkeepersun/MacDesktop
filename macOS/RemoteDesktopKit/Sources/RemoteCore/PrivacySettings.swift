import Foundation

public enum PrivacySettings: String {
    case screenRecording = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"

    public var url: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(rawValue)")!
    }
}

public enum PermissionStatus: Equatable {
    case enabled, disabled, checking, needsRestart, sessionOnly, captureFailed

    public var label: String {
        switch self {
        case .enabled: "已开启"
        case .disabled: "未开启"
        case .checking: "正在检测"
        case .needsRestart: "重启后生效"
        case .sessionOnly: "会话中可用"
        case .captureFailed: "截获失败"
        }
    }
}

public enum PermissionAction: Equatable {
    case authorize, resetAccessibility, restart

    public var label: String {
        switch self {
        case .authorize: "授权"
        case .resetAccessibility: "重置并重新授权"
        case .restart: "重新启动"
        }
    }
}
