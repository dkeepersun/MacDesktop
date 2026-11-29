import AppKit
import Foundation
import Observation

/// Reads, without changing it, whether macOS logs this user in automatically after a restart.
///
/// Without automatic login an unattended Mac mini stops at the login window and the host never starts.
@MainActor @Observable public final class HostAutoLogin {
    private static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension")!
    private let currentUser: String
    private let readAutoLoginUser: @MainActor () -> String?
    private let open: @MainActor (URL) -> Void
    private var autoLoginUser: String?

    public var isEnabled: Bool { autoLoginUser == currentUser }

    public var detail: String {
        switch autoLoginUser {
        case currentUser?:
            "已设置开机自动登录「\(currentUser)」，Mac mini 重启后会自动登录并启动主机。"
        case let other?:
            "开机自动登录的是「\(other)」，不是运行主机的「\(currentUser)」。" + instructions
        case nil:
            "没有设置开机自动登录。Mac mini 重启后会停在登录窗口，主机不会运行。" + instructions
        }
    }

    public var settingsButtonTitle: String? { isEnabled ? nil : "打开用户与群组设置" }

    private var instructions: String {
        "请在「用户与群组」里把「自动以此身份登录」设为「\(currentUser)」。开启了文件保险箱（FileVault）时无法设置。"
    }

    public convenience init() {
        self.init(currentUser: NSUserName(), readAutoLoginUser: {
            CFPreferencesCopyAppValue(
                "autoLoginUser" as CFString, "/Library/Preferences/com.apple.loginwindow" as CFString
            ) as? String
        }, openSettings: { NSWorkspace.shared.open($0) })
    }

    init(
        currentUser: String, readAutoLoginUser: @escaping @MainActor () -> String?,
        openSettings: @escaping @MainActor (URL) -> Void
    ) {
        self.currentUser = currentUser
        self.readAutoLoginUser = readAutoLoginUser
        open = openSettings
        autoLoginUser = readAutoLoginUser()
    }

    public func refresh() {
        autoLoginUser = readAutoLoginUser()
    }

    public func openSettings() {
        open(Self.settingsURL)
    }
}
