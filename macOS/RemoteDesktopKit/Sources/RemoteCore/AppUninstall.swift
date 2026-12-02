import AppKit
import Foundation
import OSLog
import Security
import ServiceManagement

/// One thing an app leaves on this Mac that 「卸载…」 removes (DKS-594). `docs/uninstall.md` lists the same items, by
/// `documentedName`, for removing them by hand; a test keeps the two the same.
public enum UninstallItem: Hashable, Sendable {
    /// The login item the host registers with `SMAppService.mainApp`, which opens it at login.
    case loginItem
    case keychainItem(KeychainItem)
    /// The app's preferences, the `UserDefaults` domain named by its bundle identifier.
    case preferences(domain: String)
    /// A file or folder, relative to the home folder.
    case homeItem(String)

    /// How `docs/uninstall.md` names the item, in backticks.
    public var documentedName: String {
        switch self {
        case .loginItem: "SMAppService.mainApp"
        case .keychainItem(let item): "\(item.service) / \(item.account)"
        case .preferences(let domain): "~/Library/Preferences/\(domain).plist"
        case .homeItem(let path): "~/\(path)"
        }
    }
}

/// What each app writes outside its bundle and removes when it uninstalls itself (DKS-594): only its own items, so
/// the other app keeps working. The files the user keeps, the received files and the exported diagnostics, are
/// not on it; neither are the system's privacy grants, which only the user removes.
public enum AppUninstall {
    public static func items(for role: Device.Role) -> [UninstallItem] {
        let id = role.bundleIdentifier
        var items: [UninstallItem] = role == .host ? [.loginItem] : []
        items += [
            .keychainItem(.deviceCredential(for: role)),
            .keychainItem(.shareCode(for: role)),
            .preferences(domain: id),
            // The debug input log and the checkpoint of the previous run (`DiagnosticExporter`), Sparkle's downloads
            // and installer, and the URL cache.
            .homeItem("Library/Caches/\(id)"),
            // What the URL loading system keeps for the app: HSTS and cookies.
            .homeItem("Library/HTTPStorages/\(id)"),
            .homeItem("Library/HTTPStorages/\(id).binarycookies"),
            .homeItem("Library/Saved Application State/\(id).savedState"),
        ]
        if role == .host {
            // The display mode to restore after a session that could not restore it (`SessionDisplayModes`).
            items.append(.homeItem("Library/Application Support/\(id)"))
        }
        return items
    }

    /// The privacy settings whose grants the user removes in System Settings: the uninstall alert opens them.
    public static func privacySettings(for role: Device.Role) -> [PrivacySettings] {
        role == .host ? [.screenRecording, .accessibility] : [.accessibility]
    }

    public static func appName(for role: Device.Role) -> String {
        role == .host ? "MacDesktop Host" : "MacDesktop Controller"
    }

    /// The menu item in each app.
    public static func menuTitle(for role: Device.Role) -> String { "卸载 \(appName(for: role))…" }

    public static let action = "卸载"

    /// What the alert says before the host or controller uninstalls itself. `goServiceReachable` false: the host
    /// cannot tell the Go service it signs out, and says so, but still uninstalls.
    public static func information(for role: Device.Role, goServiceReachable: Bool = true) -> String {
        let signOut = role == .host
            ? "会先退出登录：主机离线，分享码失效。"
            : "会先结束当前会话并退出登录。"
        let offline = role == .host && !goServiceReachable
            ? "现在连不上 Go 服务，没法通知它退出登录：这台主机的分享码要等管理员在管理台移除这台主机后才失效。仍然可以卸载。\n\n"
            : ""
        let removed = role == .host
            ? "然后关闭开机自动启动，删除钥匙串里的登录凭证和分享码、偏好设置、缓存和诊断记录，把 App 移到废纸篓并退出。"
            : "然后删除钥匙串里的登录凭证和别人分享的主机、偏好设置、缓存和诊断记录，把 App 移到废纸篓并退出。"
        let grants = role == .host ? "屏幕录制和辅助功能" : "辅助功能"
        return offline + signOut + removed + "\n\n收到的文件和导出到桌面的诊断信息会保留。\(grants)的授权要你在系统设置里自己移除。"
    }

    /// The alert, with 「取消」 the default button and 「卸载」 red (`ConfirmationAlert`), and a button for each privacy
    /// setting to remove the app's grant in.
    @MainActor public static func makeAlert(
        role: Device.Role, goServiceReachable: Bool = true, cancelTitle: String = "取消",
        openSettings: @escaping @MainActor (PrivacySettings) -> Void = { NSWorkspace.shared.open($0.url) }
    ) -> NSAlert {
        let buttons = privacySettings(for: role).map { setting in
            ActionButton(title: settingsButtonTitle(setting)) { openSettings(setting) }
        }
        // Laid out by frames, top to bottom: the alert puts the accessory under the text, at the text's left edge.
        let spacing: CGFloat = 4
        let width = buttons.map(\.frame.width).max() ?? 0
        let height = buttons.map(\.frame.height).reduce(0, +) + spacing * CGFloat(max(buttons.count - 1, 0))
        let accessory = NSView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        var top = height
        for button in buttons {
            top -= button.frame.height
            button.frame.origin = CGPoint(x: 0, y: top)
            top -= spacing
            accessory.addSubview(button)
        }
        return ConfirmationAlert.make(
            message: "卸载 \(appName(for: role))？",
            information: information(for: role, goServiceReachable: goServiceReachable),
            action: action, cancelTitle: cancelTitle, accessory: accessory
        )
    }

    public static func settingsButtonTitle(_ setting: PrivacySettings) -> String {
        switch setting {
        case .screenRecording: "打开屏幕录制设置…"
        case .accessibility: "打开辅助功能设置…"
        }
    }

    /// What the app tells the user when something stayed behind, or `nil` when everything went.
    public static func problems(in report: UninstallReport) -> String? {
        var lines = report.failedItems.map { "没能删除 \($0.documentedName)" }
        if !report.appTrashed { lines.append("没能把 App 移到废纸篓，请在访达里把它拖到废纸篓。") }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n") + "\n\n手动卸载的步骤见 docs/uninstall.md。"
    }

    /// Tells the user what stayed behind, when something did, before the app exits.
    @MainActor public static func showProblems(in report: UninstallReport) {
        guard let problems = problems(in: report) else { return }
        let notice = NSAlert()
        notice.messageText = "卸载没有全部完成"
        notice.informativeText = problems
        NSApp.activate(ignoringOtherApps: true)
        notice.runModal()
    }
}

/// A push button that runs a closure: the alert's accessory keeps no target of its own.
@MainActor private final class ActionButton: NSButton {
    private let onClick: @MainActor () -> Void

    init(title: String, onClick: @escaping @MainActor () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        keyEquivalent = ""
        target = self
        action = #selector(click)
        sizeToFit()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func click() { onClick() }
}

// MARK: - Removing the items

/// The login keychain, for the items an app removes. The apps use `SystemUninstallKeychain`; tests a fake one.
public protocol UninstallKeychain {
    /// Removes `item`: true when it is gone, also when there was none.
    func delete(_ item: KeychainItem) -> Bool
}

/// The `UserDefaults` domains of the apps.
public protocol UninstallPreferences {
    func removeDomain(_ domain: String)
}

/// The files the apps keep.
public protocol UninstallFileSystem {
    /// Removes the file or folder at `url`; a missing one counts as removed.
    func removeItem(at url: URL) throws
    func moveToTrash(_ url: URL) throws
}

/// The host's login item.
@MainActor public protocol UninstallLoginItem {
    /// Unregisters the login item, when it is registered.
    func unregister() throws
}

/// Which items stayed behind.
public struct UninstallReport: Equatable, Sendable {
    public var failedItems: [UninstallItem] = []
    public var appTrashed = false
}

/// Removes an app's items, then moves the app to the Trash (DKS-594). Only removes; signing out and quitting are
/// the app's.
@MainActor public struct AppUninstaller {
    private let role: Device.Role
    private let homeDirectory: URL
    private let appBundle: URL
    private let keychain: any UninstallKeychain
    private let preferences: any UninstallPreferences
    private let fileSystem: any UninstallFileSystem
    private let loginItem: any UninstallLoginItem
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop", category: "uninstall")

    public init(
        role: Device.Role, homeDirectory: URL, appBundle: URL, keychain: any UninstallKeychain,
        preferences: any UninstallPreferences, fileSystem: any UninstallFileSystem, loginItem: any UninstallLoginItem
    ) {
        self.role = role
        self.homeDirectory = homeDirectory
        self.appBundle = appBundle
        self.keychain = keychain
        self.preferences = preferences
        self.fileSystem = fileSystem
        self.loginItem = loginItem
    }

    /// The running app's uninstaller, on this Mac's keychain, preferences, files and login items.
    public static func system(role: Device.Role) -> Self {
        Self(role: role, homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
             appBundle: Bundle.main.bundleURL, keychain: SystemUninstallKeychain(),
             preferences: SystemUninstallPreferences(), fileSystem: SystemUninstallFileSystem(),
             loginItem: SystemUninstallLoginItem())
    }

    /// Removes every item, also after one failed, then moves the app to the Trash.
    public func run() -> UninstallReport {
        var report = UninstallReport()
        for item in AppUninstall.items(for: role) where !remove(item) {
            logger.error("Cannot remove \(item.documentedName, privacy: .public)")
            report.failedItems.append(item)
        }
        // Only an app bundle: a build run from elsewhere is not one to trash.
        if appBundle.pathExtension == "app" {
            do {
                try fileSystem.moveToTrash(appBundle)
                report.appTrashed = true
            } catch {
                logger.error("Cannot move the app to the Trash: \(error.localizedDescription, privacy: .public)")
            }
        }
        return report
    }

    private func remove(_ item: UninstallItem) -> Bool {
        switch item {
        case .loginItem:
            do { try loginItem.unregister() } catch { return false }
        case .keychainItem(let keychainItem):
            return keychain.delete(keychainItem)
        case .preferences(let domain):
            preferences.removeDomain(domain)
        case .homeItem(let path):
            do { try fileSystem.removeItem(at: homeDirectory.appending(path: path)) } catch { return false }
        }
        return true
    }
}

// MARK: - This Mac

public struct SystemUninstallKeychain: UninstallKeychain {
    public init() {}

    public func delete(_ item: KeychainItem) -> Bool {
        let status = SecItemDelete(item.query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

public struct SystemUninstallPreferences: UninstallPreferences {
    public init() {}

    public func removeDomain(_ domain: String) {
        UserDefaults.standard.removePersistentDomain(forName: domain)
        CFPreferencesAppSynchronize(domain as CFString)
    }
}

public struct SystemUninstallFileSystem: UninstallFileSystem {
    public init() {}

    public func removeItem(at url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
        }
    }

    public func moveToTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
}

@MainActor public struct SystemUninstallLoginItem: UninstallLoginItem {
    public init() {}

    public func unregister() throws {
        let service = SMAppService.mainApp
        guard service.status == .enabled || service.status == .requiresApproval else { return }
        try service.unregister()
    }
}
