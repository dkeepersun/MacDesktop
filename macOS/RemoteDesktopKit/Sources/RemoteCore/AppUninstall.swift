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
            //
            // Sparkle: this whole folder goes, and before the app moves to the Trash (`AppUninstaller.run`). Sparkle's
            // installer is a separate process that installs a downloaded update once the app has exited, however it
            // exits, and the update it puts in place of the app waits in
            // `org.sparkle-project.Sparkle/Installation` here. With that gone, and the app no longer where the
            // update would replace it, there is nothing to put back. Removing only some of this folder, or the app
            // first, opens that door again (DKS-600); `AppUninstallTests` holds the order.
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

    /// What the alert says before the host or controller uninstalls itself. `signOut` is the host's: unreachable,
    /// it cannot tell the Go service it signs out, and says so, but still uninstalls; not signed in, there is nothing
    /// to sign out of (DKS-600). The controller always says it signs out.
    public static func information(for role: Device.Role, signOut: UninstallSignOut = .signedIn) -> String {
        let hostSignOut = role == .host ? signOut : .signedIn
        let offline = hostSignOut == .unreachable
            ? "现在连不上 Go 服务，没法通知它退出登录：这台主机的分享码要等管理员在管理台移除这台主机后才失效。仍然可以卸载。\n\n"
            : ""
        let first = switch (role, hostSignOut) {
        case (.host, .notSignedIn): "这台 Mac 没有登录，跳过退出登录。"
        case (.host, _): "会先退出登录：主机离线，分享码失效。"
        case (.controller, _): "会先结束当前会话并退出登录。"
        }
        let then = hostSignOut == .notSignedIn ? "会" : "然后"
        let removed = role == .host
            ? "关闭开机自动启动，删除钥匙串里的登录凭证和分享码、偏好设置、缓存和诊断记录，把 App 移到废纸篓并退出。"
            : "删除钥匙串里的登录凭证和别人分享的主机、偏好设置、缓存和诊断记录，把 App 移到废纸篓并退出。"
        let grants = role == .host ? "屏幕录制和辅助功能" : "辅助功能"
        return offline + first + then + removed
            + "\n\n收到的文件和导出到桌面的诊断信息会保留。\(grants)的授权要你在系统设置里自己移除。"
    }

    /// The alert, with 「取消」 the default button and 「卸载」 red (`ConfirmationAlert`), and a button for each privacy
    /// setting to remove the app's grant in.
    @MainActor public static func makeAlert(
        role: Device.Role, signOut: UninstallSignOut = .signedIn, cancelTitle: String = "取消",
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
            information: information(for: role, signOut: signOut),
            action: action, cancelTitle: cancelTitle, accessory: accessory
        )
    }

    public static func settingsButtonTitle(_ setting: PrivacySettings) -> String {
        switch setting {
        case .screenRecording: "打开屏幕录制设置…"
        case .accessibility: "打开辅助功能设置…"
        }
    }

    public static let revealButtonTitle = "在访达中显示"

    /// The notice the app shows before it exits when something stayed behind (DKS-600). The user has only the app,
    /// not this repository's `docs/uninstall.md`: so the notice lists each leftover itself, as a path or a command
    /// to copy, and 「在访达中显示」 selects the leftover files in the Finder. The button keeps the notice open.
    @MainActor public static func makeLeftoversNotice(
        _ leftovers: [UninstallLeftover],
        reveal: @escaping @MainActor ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    ) -> NSAlert {
        let notice = NSAlert()
        notice.messageText = "卸载没有全部完成"
        notice.informativeText = "下面这些没能删除，请手动处理。可以选中文字复制。"
        notice.addButton(withTitle: "好")

        let width: CGFloat = 420
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: width, height: 0))
        // One leftover a paragraph: a long path wraps under its own first line, indented, and the next starts apart.
        let paragraph = NSMutableParagraphStyle()
        paragraph.headIndent = 16
        paragraph.paragraphSpacing = 6
        text.textStorage?.setAttributedString(NSAttributedString(
            string: leftovers.map(\.line).joined(separator: "\n"),
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                         .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        ))
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.sizeToFit()
        let textHeight = min(text.frame.height, 320)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: width, height: textHeight))
        scroll.documentView = text
        scroll.hasVerticalScroller = text.frame.height > textHeight
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let files = leftovers.compactMap(\.file)
        let button = files.isEmpty ? nil : ActionButton(title: revealButtonTitle) { reveal(files) }
        let spacing: CGFloat = 8
        let buttonHeight = button.map { $0.frame.height + spacing } ?? 0
        let accessory = NSView(frame: CGRect(x: 0, y: 0, width: width, height: textHeight + buttonHeight))
        scroll.frame.origin.y = buttonHeight
        accessory.addSubview(scroll)
        if let button {
            button.frame.origin = .zero
            accessory.addSubview(button)
        }
        notice.accessoryView = accessory
        return notice
    }

    /// Shows `leftovers` and returns once the user closed the notice.
    @MainActor public static func showLeftovers(_ leftovers: [UninstallLeftover]) {
        NSApp.activate(ignoringOtherApps: true)
        makeLeftoversNotice(leftovers).runModal()
    }
}

/// Whether the host can sign out before it uninstalls, which its alert says (DKS-600).
public enum UninstallSignOut: Sendable {
    /// Signed in and connected: the Go service hears that the host signs out.
    case signedIn
    /// Signed in, but the Go service cannot be reached: the share code ends only when an administrator removes the
    /// host.
    case unreachable
    /// Nothing to sign out of: the host never signed in, or signed out.
    case notSignedIn
}

/// Something that stayed behind, as the notice lists it (DKS-600).
public struct UninstallLeftover: Equatable, Sendable {
    /// What to remove by hand: a full path, or the command or setting that removes it. The user can copy it.
    public var line: String
    /// The file or folder 「在访达中显示」 selects, if it is one the user may remove in the Finder.
    public var file: URL?

    public init(line: String, file: URL? = nil) {
        self.line = line
        self.file = file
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
    ///
    /// The order is Sparkle's barrier (DKS-600): the items, `Library/Caches/<bundle id>` among them, go first, and
    /// only then the app. By the time the app leaves its place, the downloaded update Sparkle's installer would put
    /// there after the app exits is gone; see `AppUninstall.items(for:)`.
    public func run() -> UninstallReport {
        var report = UninstallReport(failedItems: removeItems())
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

    /// Removes every item, also after one failed: the ones that stayed. Removing again is harmless: what is gone
    /// counts as removed.
    @discardableResult public func removeItems() -> [UninstallItem] {
        AppUninstall.items(for: role).filter { item in
            guard !remove(item) else { return false }
            logger.error("Cannot remove \(item.documentedName, privacy: .public)")
            return true
        }
    }

    /// What `report` says stayed behind, for the user to remove by hand: full paths, and the commands
    /// `docs/uninstall.md` gives for what is no file.
    public func leftovers(in report: UninstallReport) -> [UninstallLeftover] {
        var leftovers = report.failedItems.map { item -> UninstallLeftover in
            switch item {
            case .loginItem:
                return UninstallLeftover(
                    line: "登录项：系统设置 › 通用 › 登录项与扩展，在「登录时打开」里移除 \(AppUninstall.appName(for: role))")
            case .keychainItem(let keychainItem):
                return UninstallLeftover(line: "security delete-generic-password -s \(keychainItem.service) -a \(keychainItem.account)")
            case .preferences(let domain):
                // Not the plist: `cfprefsd` keeps the domain and would write it again.
                return UninstallLeftover(line: "defaults delete \(domain)")
            case .homeItem(let path):
                let url = homeDirectory.appending(path: path)
                return UninstallLeftover(line: url.path(percentEncoded: false), file: url)
            }
        }
        if !report.appTrashed {
            leftovers.append(UninstallLeftover(line: "\(appBundle.path(percentEncoded: false))（请拖到废纸篓）",
                                               file: appBundle))
        }
        return leftovers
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

/// What 「卸载…」 does once the user confirmed it, the same in both apps (DKS-594, DKS-600). Each app passes its own
/// steps; `run()` keeps their order.
@MainActor public struct UninstallSequence {
    /// Closes the app's windows: signing out would otherwise show the sign-in in them before the app exits.
    public var closeWindows: @MainActor () -> Void
    /// Stops a downloaded update from installing while the app uninstalls: Sparkle would quit the app for it.
    public var stopUpdates: @MainActor () -> Void
    /// Signs out and closes the connection to the Go service.
    public var signOut: @MainActor () async -> Void
    /// Writes what the diagnostics still write, before their folder goes.
    public var finishPendingWork: @MainActor () async -> Void
    public var uninstaller: AppUninstaller
    /// Tells the user what stayed behind; returns once they closed the notice.
    public var showLeftovers: @MainActor ([UninstallLeftover]) -> Void

    public init(
        closeWindows: @escaping @MainActor () -> Void, stopUpdates: @escaping @MainActor () -> Void,
        signOut: @escaping @MainActor () async -> Void, finishPendingWork: @escaping @MainActor () async -> Void,
        uninstaller: AppUninstaller,
        showLeftovers: @escaping @MainActor ([UninstallLeftover]) -> Void = AppUninstall.showLeftovers
    ) {
        self.closeWindows = closeWindows
        self.stopUpdates = stopUpdates
        self.signOut = signOut
        self.finishPendingWork = finishPendingWork
        self.uninstaller = uninstaller
        self.showLeftovers = showLeftovers
    }

    /// Runs the steps; the app exits right after, without `terminate`, which would write again what went.
    @discardableResult public func run() async -> UninstallReport {
        closeWindows()
        stopUpdates()
        await signOut()
        await finishPendingWork()
        let report = uninstaller.run()
        let leftovers = uninstaller.leftovers(in: report)
        guard !leftovers.isEmpty else { return report }
        showLeftovers(leftovers)
        // The run loop turned while the notice was up: AppKit may have saved the windows' state again, and the URL
        // loading system its cache and cookies. They go again, and what still cannot go is on the notice already.
        uninstaller.removeItems()
        return report
    }
}

// MARK: - This Mac

public struct SystemUninstallKeychain: UninstallKeychain {
    private let secItemDelete: @Sendable (CFDictionary) -> OSStatus

    /// `secItemDelete` is `SecItemDelete`; tests pass one that records the query instead of touching the keychain.
    public init(secItemDelete: @escaping @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }) {
        self.secItemDelete = secItemDelete
    }

    /// Deletes with `KeychainItem.query`: class, service and account, so only this one item goes. A query without
    /// the account would delete every item of the service (DKS-600).
    public func delete(_ item: KeychainItem) -> Bool {
        let status = secItemDelete(item.query as CFDictionary)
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
