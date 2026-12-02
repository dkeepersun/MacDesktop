import AppKit
@testable import HostCore
@testable import RemoteCore
import Testing

/// DKS-548 H1 (from DKS-585): every alert that asks before ending something has 「取消」 as its default button, so
/// Return cancels, and Esc cancels too; the action is red and has no key.
///
/// In the Chinese apps 「取消」 is AppKit's localized 「Cancel」, to which `NSAlert` gives Esc and not Return when the
/// keys are left to it. AppKit runs in English here, so each alert is also built with this process's localized 「Cancel」
/// as the title: both must hold.
@Suite @MainActor struct ConfirmationAlertTests {
    /// Each alert that asks first, in both apps.
    enum Confirmation: String, CaseIterable, Sendable {
        case hostSignOut = "主机退出登录", replaceShareCode = "换一个分享码", installUpdate = "会话中安装更新"
        case disconnectSession = "断开会话", controllerSignOut = "控制端退出登录", removeSharedHost = "移除别人分享的主机"
        case hostUninstall = "卸载主机", hostUninstallOffline = "连不上 Go 服务时卸载主机"
        case hostUninstallNotSignedIn = "没登录时卸载主机", controllerUninstall = "卸载控制端"

        var action: String {
            switch self {
            case .hostSignOut, .controllerSignOut: "退出登录"
            case .replaceShareCode: "换一个"
            case .installUpdate: "结束会话并安装"
            case .disconnectSession: "断开会话"
            case .removeSharedHost: "移除"
            case .hostUninstall, .hostUninstallOffline, .hostUninstallNotSignedIn, .controllerUninstall: "卸载"
            }
        }

        /// The buttons under the text that are neither 「取消」 nor the action: the uninstall alert's, which open the
        /// privacy settings (DKS-594).
        var accessoryButtons: [String] {
            switch self {
            case .hostUninstall, .hostUninstallOffline, .hostUninstallNotSignedIn:
                AppUninstall.privacySettings(for: .host).map(AppUninstall.settingsButtonTitle)
            case .controllerUninstall: AppUninstall.privacySettings(for: .controller).map(AppUninstall.settingsButtonTitle)
            default: []
            }
        }

        /// The alert as the app builds it.
        @MainActor func make(cancelTitle: String) -> NSAlert {
            switch self {
            case .hostSignOut: HostSignOut.makeAlert(cancelTitle: cancelTitle)
            case .replaceShareCode: HostShareCodeRows.makeReplacementAlert(cancelTitle: cancelTitle)
            case .installUpdate: HostUpdateRows.makeAlert(cancelTitle: cancelTitle)
            case .disconnectSession:
                HostSessionRecovery.makeAlert(reason: "dk 的 MacBook Pro 暂时不能操作这台 Mac", guidance: "断开后可以重新连接。",
                                              offersDisconnect: true, cancelTitle: cancelTitle)
            case .controllerSignOut: ControllerAccountText.makeSignOutAlert(cancelTitle: cancelTitle)
            case .removeSharedHost: RemoveSharedHostText.makeAlert(hostName: "老张的 Mac mini", cancelTitle: cancelTitle)
            case .hostUninstall: AppUninstall.makeAlert(role: .host, cancelTitle: cancelTitle)
            case .hostUninstallOffline: AppUninstall.makeAlert(role: .host, signOut: .unreachable, cancelTitle: cancelTitle)
            case .hostUninstallNotSignedIn:
                AppUninstall.makeAlert(role: .host, signOut: .notSignedIn, cancelTitle: cancelTitle)
            case .controllerUninstall: AppUninstall.makeAlert(role: .controller, cancelTitle: cancelTitle)
            }
        }
    }

    @Test(arguments: Confirmation.allCases,
          ["取消", Bundle(for: NSAlert.self).localizedString(forKey: "Cancel", value: nil, table: nil)])
    func returnAndEscapeCancel(confirmation: Confirmation, cancelTitle: String) throws {
        let name = confirmation.rawValue, action = confirmation.action
        let alert = confirmation.make(cancelTitle: cancelTitle)
        // `ConfirmationAlert.confirm(_:)` acts on the second button.
        #expect(alert.buttons.map(\.title) == [cancelTitle, action], "\(name)")
        let cancel = try #require(alert.buttons.first)
        let act = try #require(alert.buttons.last)
        #expect(cancel.keyEquivalent == "\r", "\(name) 的「取消」不是默认按钮")
        #expect(act.keyEquivalent.isEmpty, "\(name) 的「\(action)」有快捷键「\(act.keyEquivalent)」")
        #expect(act.hasDestructiveAction, "\(name) 的「\(action)」不是红字")

        // The keys, pressed in the alert's panel off screen after it laid out again, as `runModal()` does.
        alert.layout()
        // VoiceOver finds the two buttons, and the accessory's, and not the one that takes Esc.
        #expect(Self.accessibleButtons(in: alert.window) == ([cancelTitle, action] + confirmation.accessoryButtons).sorted(),
                "\(name)")
        let clicks = ButtonClicks()
        for button in alert.buttons {
            button.target = clicks
            button.action = #selector(ButtonClicks.click(_:))
        }
        for (characters, keyCode) in [("\r", UInt16(36)), ("\u{1b}", UInt16(53))] {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: alert.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
            alert.window.keyDown(with: event)
        }
        #expect(clicks.titles == [cancelTitle, cancelTitle], "\(name)：回车和 Esc 点到的是 \(clicks.titles)")

        // What `runModal()` answers for each button is its tag (DKS-592): clicking 「取消」, Return and Esc do nothing, and
        // only the action goes ahead.
        let response = { (button: NSButton) in NSApplication.ModalResponse(rawValue: button.tag) }
        #expect(!ConfirmationAlert.confirms(response(cancel)), "\(name)：点「\(cancelTitle)」会执行操作")
        #expect(clicks.tags.count == 2, "\(name)")
        for tag in clicks.tags {
            #expect(!ConfirmationAlert.confirms(NSApplication.ModalResponse(rawValue: tag)), "\(name)：回车或 Esc 会执行操作")
        }
        #expect(ConfirmationAlert.confirms(response(act)), "\(name)：点「\(action)」不执行操作")
    }

    /// What each alert says the action does.
    @Test func theAlertsSayWhatEnds() {
        let signOut = HostSignOut.makeAlert()
        #expect(signOut.informativeText.contains("离线"))
        #expect(signOut.informativeText.contains("分享码也会失效"))
        #expect(HostShareCodeRows.makeReplacementAlert().informativeText.contains("旧的分享码会立即失效"))
        #expect(HostUpdateRows.makeAlert().informativeText.hasPrefix("会结束当前会话。"))
        #expect(ControllerAccountText.makeSignOutAlert().informativeText.hasPrefix("会结束当前会话。"))
        #expect(RemoveSharedHostText.makeAlert(hostName: "老张的 Mac mini").messageText == "移除「老张的 Mac mini」？")
    }

    /// The uninstall alert's buttons under the text open the privacy settings to remove the app's grants in, and
    /// leave the alert open (DKS-594).
    @Test(arguments: [Device.Role.host, .controller])
    func uninstallOpensThePrivacySettings(role: Device.Role) throws {
        var opened: [PrivacySettings] = []
        let alert = AppUninstall.makeAlert(role: role) { opened.append($0) }
        let accessory = try #require(alert.accessoryView)
        let buttons = accessory.subviews.compactMap { $0 as? NSButton }
        #expect(buttons.map(\.title) == AppUninstall.privacySettings(for: role).map(AppUninstall.settingsButtonTitle))
        #expect(buttons.allSatisfy { $0.keyEquivalent.isEmpty })
        buttons.forEach { $0.performClick(nil) }
        #expect(opened == AppUninstall.privacySettings(for: role))
    }

    /// What stayed behind is listed in the notice itself, as text to select and copy, and 「在访达中显示」 selects the
    /// leftover files, and only those, in the Finder without closing the notice (DKS-600).
    @Test func leftoversNoticeListsWhatStayedAndShowsItInTheFinder() throws {
        let leftovers = AlertSnapshots.leftovers
        var revealed: [[URL]] = []
        let notice = AppUninstall.makeLeftoversNotice(leftovers) { revealed.append($0) }
        #expect(notice.buttons.map(\.title) == ["好"])
        #expect(!notice.informativeText.contains("docs/"))

        let accessory = try #require(notice.accessoryView)
        let views = Self.descendants(of: accessory)
        let text = try #require(views.compactMap { $0 as? NSTextView }.first)
        #expect(text.string == leftovers.map(\.line).joined(separator: "\n"))
        #expect(text.isSelectable)
        #expect(!text.isEditable)
        let lines = text.string.split(separator: "\n").map(String.init)
        #expect(lines.contains("/Users/dk/Library/Caches/com.dkeepersun.macdesktop.host"))
        #expect(lines.contains("/Users/dk/Library/Saved Application State/com.dkeepersun.macdesktop.host.savedState"))
        #expect(lines.contains("security delete-generic-password -s com.dkeepersun.macdesktop.host -a deviceCredential"))
        #expect(lines.contains("defaults delete com.dkeepersun.macdesktop.host"))
        #expect(lines.contains("/Applications/MacDesktop Host.app（请拖到废纸篓）"))

        let reveal = try #require(views.compactMap { $0 as? NSButton }.first { $0.title == AppUninstall.revealButtonTitle })
        #expect(reveal.keyEquivalent.isEmpty)
        reveal.performClick(nil)
        let files = leftovers.compactMap(\.file)
        #expect(revealed == [files])
        #expect(files.map { $0.path(percentEncoded: false) }.contains("/Applications/MacDesktop Host.app"))
        // The preferences go with `defaults delete`: the Finder does not show the plist, which `cfprefsd` keeps.
        #expect(!files.contains { $0.path(percentEncoded: false).contains("Preferences") })

        // Nothing to show in the Finder: no button.
        let keychainOnly = AppUninstall.makeLeftoversNotice([UninstallLeftover(line: "security delete-generic-password")])
        let keychainViews = Self.descendants(of: try #require(keychainOnly.accessoryView))
        #expect(!keychainViews.contains { ($0 as? NSButton)?.title == AppUninstall.revealButtonTitle })
    }

    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants)
    }

    /// Without a controller to disconnect, the session row's alert only explains, with 「好」.
    @Test func sessionRecoveryWithoutAControllerOnlyExplains() {
        let alert = HostSessionRecovery.makeAlert(reason: "无法连接", guidance: "请检查网络。", offersDisconnect: false)
        #expect(alert.buttons.map(\.title) == ["好"])
        #expect(!alert.buttons.contains { $0.hasDestructiveAction })
    }

    /// The titles of the buttons an assistive app finds in `window`, sorted: the accessibility elements with the button
    /// role, walked through `accessibilityChildren()`.
    private static func accessibleButtons(in window: NSWindow) -> [String] {
        var titles: [String] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ element: Any, depth: Int) {
            let object = element as AnyObject
            guard depth < 30, visited.insert(ObjectIdentifier(object)).inserted else { return }
            let role: NSAccessibility.Role? = object.accessibilityRole?() ?? nil
            if object.isAccessibilityElement?() == true, role == .button {
                let title: String? = object.accessibilityTitle?() ?? nil
                let label: String? = object.accessibilityLabel?() ?? nil
                titles.append(title ?? label ?? "")
            }
            for child in (object.accessibilityChildren?() ?? nil) ?? [] { walk(child, depth: depth + 1) }
        }
        walk(window, depth: 0)
        return titles.sorted()
    }
}

/// The alert buttons a key clicked, in order.
@MainActor private final class ButtonClicks: NSObject {
    var titles: [String] = []
    /// Their tags, which `NSAlert` answers `runModal()` with.
    var tags: [Int] = []

    @objc func click(_ sender: NSButton) {
        titles.append(sender.title)
        tags.append(sender.tag)
    }
}
