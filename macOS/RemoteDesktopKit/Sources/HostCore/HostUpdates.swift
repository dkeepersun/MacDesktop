import Foundation
import Observation

/// The part of Sparkle the host uses (DKS-504). The app wraps Sparkle in it, so HostCore does not depend on Sparkle
/// and tests use a fake.
@MainActor public protocol HostUpdater: AnyObject {
    /// Starts Sparkle's scheduled background checks and downloads. From then on the adapter reports what Sparkle
    /// does to `delegate`.
    func start(delegate: HostUpdates)
    /// Checks now and shows Sparkle's standard window: only when the owner asks, as when the Go service refuses this
    /// version (DKS-543).
    func checkForUpdates()
}

/// What an update needs from the host's sessions. `HostSessionEngine` is the real one.
@MainActor public protocol HostUpdateSessions: AnyObject {
    /// A session is on or being set up.
    var hasSession: Bool { get }
    /// When a session request last arrived, refused ones included, or a session last ended.
    var lastSessionActivity: ContinuousClock.Instant? { get }
    /// Reports `updating` to the Go service and refuses every session request from now on.
    func beginUpdating()
    /// The update did not install: sessions are accepted again.
    func endUpdating()
    /// Ends the current session, for an update the owner chose to install now.
    func endSessionForUpdate() async
}

extension HostSessionEngine: HostUpdateSessions {
    public var hasSession: Bool { state.active }
    public var lastSessionActivity: ContinuousClock.Instant? { lastSessionActivityAt }
    public func beginUpdating() { isUpdating = true }
    public func endUpdating() { isUpdating = false }
    public func endSessionForUpdate() async { await endForUpdate()?.value }
}

/// When the host updates itself (DKS-504). Sparkle checks and downloads in the background; the host installs a
/// downloaded update once nobody has used or asked for a session for five minutes, and never interrupts one by
/// itself. Nothing pops up: the menu's 「更新」 row shows how it goes. As a fallback Sparkle still installs the
/// update when the host quits.
@MainActor @Observable public final class HostUpdates {
    public enum InstallNowResult: Equatable, Sendable {
        case started
        /// A session is on: the owner confirms that it ends, then calls `installNowEndingSession()`.
        case needsConfirmation
        case unavailable
    }

    private enum Phase: Equatable {
        case upToDate
        case downloading(version: String)
        case ready(version: String)
        case installing(version: String?)
        case failed(reason: String)
    }

    public static let unconfiguredReason = "这个版本没有配置更新"
    public static let readOnlyLocationReason = "主机装在当前用户不能修改的位置，自动更新装不上。请用最新的 DMG 或 .pkg 重新安装"
    /// How long nobody may have asked for a session, or had one, before the host installs.
    static let idleTime: Duration = .seconds(300)
    /// How often the host looks again while a session is on.
    static let sessionCheckInterval: Duration = .seconds(10)
    /// Time for the `updating` report to reach the Go service before Sparkle quits the host.
    static let reportTime: Duration = .seconds(1)
    /// Sparkle quits the host to install. A host still running by then accepts sessions again.
    static let installTimeout: Duration = .seconds(120)

    @ObservationIgnored private let updater: any HostUpdater
    @ObservationIgnored private let sessions: any HostUpdateSessions
    @ObservationIgnored private let canReplaceApp: @MainActor () -> Bool
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    private let isConfigured: Bool
    private let currentVersion: String
    @ObservationIgnored private var startedAt: ContinuousClock.Instant?
    private var phase = Phase.upToDate
    private var appIsReplaceable = true
    @ObservationIgnored private var pendingInstall: (@MainActor () -> Void)?
    @ObservationIgnored private var idleWait: Task<Void, Never>?
    /// The host uninstalls itself: no update installs any more.
    @ObservationIgnored private var uninstalling = false
    private var lastCheck: Date?
    private var lastCheckError: String?

    /// `publicKey` is the build's `SUPublicEDKey`: without it Sparkle cannot verify an update, so the updater never
    /// starts. `canReplaceApp` tells whether this user may replace the app where it is installed.
    public init(
        publicKey: String?, currentVersion: String, updater: any HostUpdater, sessions: any HostUpdateSessions,
        canReplaceApp: @escaping @MainActor () -> Bool,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        isConfigured = !(publicKey ?? "").allSatisfy(\.isWhitespace)
        self.currentVersion = currentVersion
        self.updater = updater
        self.sessions = sessions
        self.canReplaceApp = canReplaceApp
        self.now = now
        self.sleep = sleep
    }

    /// Whether this user may replace the app at `url`: Sparkle swaps the bundle inside its folder. Without it the
    /// update needs an administrator, and the host never shows the authorization prompt.
    public nonisolated static func canReplace(appAt url: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.isWritableFile(atPath: url.path)
            && fileManager.isWritableFile(atPath: url.deletingLastPathComponent().path)
    }

    public func start() {
        guard isConfigured, startedAt == nil else { return }
        startedAt = now()
        appIsReplaceable = canReplaceApp()
        guard appIsReplaceable else { return }
        updater.start(delegate: self)
    }

    // MARK: What Sparkle reports

    public func downloading(version: String) {
        guard !hasDownload else { return }
        phase = .downloading(version: version)
    }

    /// Sparkle downloaded an update and hands over when to install it: `install` installs it and relaunches the host.
    public func readyToInstall(version: String, install: @escaping @MainActor () -> Void) {
        // Sparkle may hand the update over again; the installation already under way keeps going.
        if case .installing = phase { return }
        pendingInstall = install
        phase = .ready(version: version)
        appIsReplaceable = canReplaceApp()
        installWhenIdle()
    }

    /// Sparkle is installing, on its own as the host quits or after `install`.
    public func installing() {
        if case .installing = phase { return }
        phase = .installing(version: pendingVersion)
    }

    public func upToDate() {
        guard !hasDownload else { return }
        phase = .upToDate
    }

    public func failed(_ reason: String) {
        if case .installing = phase { sessions.endUpdating() }
        idleWait?.cancel()
        idleWait = nil
        pendingInstall = nil
        phase = .failed(reason: reason)
    }

    /// An update check ended, at Sparkle's `lastUpdateCheckDate`, for the diagnostics.
    public func checkFinished(at date: Date?, error: String?) {
        lastCheck = date ?? lastCheck
        lastCheckError = error
    }

    // MARK: The menu

    /// The 「更新」 row.
    public var menuDetail: String {
        guard isConfigured else { return Self.unconfiguredReason }
        guard appIsReplaceable else { return Self.readOnlyLocationReason }
        return switch phase {
        case .upToDate: "已是最新"
        case let .downloading(version): "正在下载 \(version)"
        case let .ready(version): "已下载 \(version)，空闲时安装"
        case .installing: "正在安装"
        case let .failed(reason): "更新失败：\(reason)"
        }
    }

    /// The row shows a problem rather than progress.
    public var hasProblem: Bool {
        guard isConfigured else { return false }
        if !appIsReplaceable { return true }
        if case .failed = phase { return true }
        return false
    }

    /// 「立即安装」 shows with a downloaded update the host can install.
    public var canInstallNow: Bool {
        guard isConfigured, appIsReplaceable, !uninstalling, case .ready = phase else { return false }
        return pendingInstall != nil
    }

    /// Only an app the user cannot replace needs the owner (DKS-521): it never updates until reinstalled. A waiting
    /// update installs by itself, and Sparkle retries a failed check or download at its next check.
    public var needsAttention: Bool { isConfigured && !appIsReplaceable }

    /// Whether 「检查更新…」 is enabled: Sparkle runs, and this user can replace the app.
    public var canCheckForUpdates: Bool { isConfigured && appIsReplaceable && startedAt != nil }

    /// 「检查更新…」 in the host window when the Go service refuses this version (DKS-543).
    public func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updater.checkForUpdates()
    }

    /// Why 「检查更新…」 can never be used in this installation; nil when it can, as `ControllerUpdates` says it.
    public var unavailableReason: String? {
        guard isConfigured else { return Self.unconfiguredReason }
        return appIsReplaceable ? nil : Self.readOnlyLocationReason
    }

    public func installNow() -> InstallNowResult {
        appIsReplaceable = canReplaceApp()
        guard canInstallNow else { return .unavailable }
        if sessions.hasSession { return .needsConfirmation }
        startInstalling(endingSession: false)
        return .started
    }

    /// The owner confirmed that the session ends.
    public func installNowEndingSession() {
        appIsReplaceable = canReplaceApp()
        guard canInstallNow else { return }
        startInstalling(endingSession: true)
    }

    /// 「卸载 MacDesktop Host…」 (DKS-600): a downloaded update no longer installs, as `ControllerUpdates`'
    /// `prepareToTerminate()` does for the controller. The wait for five idle minutes ends, and one that ended in
    /// the meantime does not hand the update to Sparkle, which would quit the host to install it.
    public func stopForUninstall() {
        uninstalling = true
        idleWait?.cancel()
        idleWait = nil
        pendingInstall = nil
    }

    /// For 「导出诊断信息…」.
    public var diagnosticLines: [String] {
        [
            "更新：\(menuDetail)",
            "当前版本：\(currentVersion)",
            "待安装版本：\(pendingVersion ?? "无")",
            "最近一次检查更新：\(lastCheck?.ISO8601Format() ?? "还没有检查过")",
            "最近一次检查的错误：\(lastCheckError ?? "无")",
        ]
    }

    // MARK: Installing

    private var hasDownload: Bool {
        switch phase {
        case .ready, .installing: true
        case .upToDate, .downloading, .failed: false
        }
    }

    private var pendingVersion: String? {
        switch phase {
        case let .ready(version): version
        case let .installing(version): version
        case .upToDate, .downloading, .failed: nil
        }
    }

    private func installWhenIdle() {
        idleWait?.cancel()
        idleWait = Task { [weak self] in
            while let updates = self, !Task.isCancelled, updates.canInstallNow {
                guard let wait = updates.timeUntilIdle() else {
                    await updates.install(endingSession: false)
                    return
                }
                do { try await updates.sleep(wait) } catch { return }
            }
        }
    }

    /// How long until nobody had or asked for a session for five minutes; `nil` once that is the case. The host
    /// does not know about requests before it started, so those five minutes also count from then.
    private func timeUntilIdle() -> Duration? {
        if sessions.hasSession { return Self.sessionCheckInterval }
        guard let latest = [sessions.lastSessionActivity, startedAt].compactMap(\.self).max() else { return nil }
        let idle = latest.duration(to: now())
        return idle < Self.idleTime ? Self.idleTime - idle : nil
    }

    private func startInstalling(endingSession: Bool) {
        idleWait?.cancel()
        idleWait = nil
        Task { await install(endingSession: endingSession) }
    }

    private func install(endingSession: Bool) async {
        appIsReplaceable = canReplaceApp()
        guard canInstallNow, let install = pendingInstall, case let .ready(version) = phase else { return }
        pendingInstall = nil
        phase = .installing(version: version)
        // No new session may start while the current one ends and Sparkle installs.
        sessions.beginUpdating()
        if endingSession { await sessions.endSessionForUpdate() }
        try? await sleep(Self.reportTime)
        guard case .installing = phase, !uninstalling else { return }
        install()
        try? await sleep(Self.installTimeout)
        guard case .installing = phase else { return }
        failed("安装没有开始，主机下次退出时会再装")
    }
}
