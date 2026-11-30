import AppKit
import HostCore
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra {
            HostWindowLayout.menuPanel(
                HostMenuContent(
                    engine: startup.engine, session: startup.engine, onboarding: startup.onboarding,
                    account: startup.account, updates: startup.updates,
                    goService: startup.signaling.connectionState,
                    actions: HostMenuActions(
                        retryGoService: startup.onboarding.retry,
                        showSetup: startup.showSetup,
                        showSessionRecovery: startup.showSessionRecovery,
                        disconnect: startup.engine.disconnectFromMenu,
                        signOut: startup.signOut,
                        exportDiagnostics: startup.exportDiagnostics,
                        showSettings: startup.showSettings
                    )
                )
            )
        } label: {
            startup.engine.menuIcon.label
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let diagnostics = DiagnosticExporter(role: .host)
    private let loginItem = HostLoginItemSettings()
    private let autoLogin = HostAutoLogin()
    private let screenLockSetting = HostScreenLockSetting()
    private let legacyApp = HostLegacyApp()
    private lazy var identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "hostName"))
    private var serverAddressOverride = ServerAddress.override()
    private lazy var serverAddress = ServerAddress.resolve(override: serverAddressOverride)
    lazy var account = AccountSignIn(
        device: AccountDevice(role: .host, installationID: identity.id, name: identity.name),
        serverAddress: serverAddress, storage: KeychainDeviceCredentialStore(for: .host)
    )
    lazy var signaling = HostSignaling(account: account, shareCodes: KeychainShareCodeStore<HostShareCode>(for: .host))
    lazy var engine = HostSessionEngine(
        makeCapture: { ScreenCaptureKitDisplay() }, permissionProbe: ScreenCaptureKitDisplay(),
        power: SystemHostPowerManagement(),
        notifications: SystemHostNotifications(),
        access: SystemHostPermissionAccess(),
        // Not before the host signs in (DKS-510): `onboarding` starts them.
        startsPermissionChecks: false,
        displayModes: SessionDisplayModes(control: CoreGraphicsDisplayModes()),
        screenLock: SystemHostScreenLock(),
        secondsSinceLocalInput: HostLocalInput.secondsSinceLastInput,
        thumbnails: HostThumbnailing(capture: ScreenCaptureKitDisplay.captureThumbnail),
        diagnosticDebugLog: diagnostics.debugLog,
        cursorSource: SystemCursorSource(),
        clipboard: SystemClipboard.general,
        fileTransfers: FileTransferConfiguration(receivingFolder: LocalReceivingFolder.standard(for: .host),
                                                 confirmLargeFiles: FileTransferConfirmation.ask),
        revealDroppedFiles: { NSWorkspace.shared.activateFileViewerSelecting($0) },
        makePeer: WebRTCSessionFactory.monitoringHostEncoder().makePeer, send: signaling.send
    )
    lazy var updates = HostUpdates(
        publicKey: Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
        currentVersion: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知")"
            + "（\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知")）",
        updater: SparkleHostUpdater(), sessions: engine,
        canReplaceApp: { HostUpdates.canReplace(appAt: Bundle.main.bundleURL) }
    )
    lazy var onboarding = HostOnboarding(
        account: account, signaling: signaling, engine: engine, loginItem: loginItem, legacyApp: legacyApp,
        connect: { [weak self] in self?.connect() }, showSetup: { [weak self] in self?.showSetup() }
    )
    private var guide: NSWindow?
    private var settings: NSWindow?
    private var loginItemStatusTask: Task<Void, Never>?
    private var isTerminating = false

    func exportDiagnostics() {
        guard !isTerminating else { return }
        let permissions = engine.permissions
        diagnostics.exportToDesktop(
            sessionStatistics: engine.sessionDiagnosticsText,
            permissions: [
                "屏幕录制：\(permissions.screenRecordingStatus.label)",
                "辅助功能：\(permissions.accessibilityStatus.label)",
                "通知：\(engine.notificationPermissionStatus.label)",
            ] + updates.diagnosticLines,
            serverAddress: serverAddress
        )
    }

    func showSettings() {
        if settings == nil {
            settings = makeWindow(title: "主机设置",
                                  content: HostSettings(loginItem: loginItem, account: account, signaling: signaling,
                                                        engine: engine))
            settings?.delegate = self
        }
        bringToFront(settings)
    }

    private func startRefreshingLoginItem() {
        loginItem.refresh()
        autoLogin.refresh()
        legacyApp.refresh()
        Task { await screenLockSetting.refresh() }
        if loginItemStatusTask == nil {
            loginItemStatusTask = Task { [loginItem, autoLogin, legacyApp, screenLockSetting] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                    loginItem.refresh()
                    autoLogin.refresh()
                    legacyApp.refresh()
                    // A slow read must not hold up the other checks.
                    Task { await screenLockSetting.refresh() }
                }
            }
        }
    }

    /// While a window is open, the host shows in the Dock (DKS-521), so a minimized window can be restored from it.
    private func bringToFront(_ window: NSWindow?) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        startRefreshingLoginItem()
    }

    /// The last window closed: the host leaves the Dock and stays in the menu bar.
    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        let stillOpen = windows.contains { $0 !== closing && ($0.isVisible || $0.isMiniaturized) }
        guard !stillOpen else { return }
        loginItemStatusTask?.cancel()
        loginItemStatusTask = nil
        NSApp.setActivationPolicy(.accessory)
    }

    /// Clicking the Dock icon restores the minimized windows, also while another one is open, and opens the host
    /// window when none is open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let minimized = windows.filter(\.isMiniaturized)
        minimized.forEach { $0.deminiaturize(nil) }
        if !flag, minimized.isEmpty { showSetup() }
        return false
    }

    private var windows: [NSWindow] { [guide, settings].compactMap { $0 } }

    func showSetup() {
        if guide == nil {
            let content = HostWindowLayout.permissionGuide(VStack(alignment: .leading, spacing: 18) {
                HostUpdateLocationNotice(updates: updates)
                HostSetup(onboarding: onboarding, engine: engine, account: account, signaling: signaling,
                          loginItem: loginItem, autoLogin: autoLogin, screenLockSetting: screenLockSetting,
                          legacyApp: legacyApp,
                          changeServerAddress: { [weak self] in self?.changeServerAddress(to: $0) },
                          signInAgain: { [weak self] in self?.signInAgain() },
                          signOut: { [weak self] in self?.signOut() })
            })
            guide = makeWindow(title: "设置主机", content: content)
            guide?.delegate = self
        }
        bringToFront(guide)
    }

    func signOut() {
        let alert = NSAlert()
        alert.messageText = "退出登录？"
        alert.informativeText = "会结束当前会话。" + HostSetup.signOutNote
        alert.addButton(withTitle: "退出登录")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // Signed out, `onboarding` opens the setup window at the sign-in step.
        Task { await signaling.signOut(engine: engine) }
    }

    /// The sign-in step's Go service address. A credential from another Go service no longer counts.
    private func changeServerAddress(to override: String) {
        ServerAddress.saveOverride(override, replacing: serverAddressOverride)
        serverAddressOverride = override.trimmingCharacters(in: .whitespacesAndNewlines)
        serverAddress = ServerAddress.resolve(override: serverAddressOverride)
        account.serverAddressChanged(to: serverAddress)
        connect()
    }

    /// Back to the sign-in step, from a host that has not connected with its new credential yet, to change the Go
    /// service address: the credential belongs to the old one.
    private func signInAgain() {
        Task { await signaling.signOut(engine: engine) }
    }

    func showSessionRecovery(reason: String, guidance: String, disconnectInstallationID: String?) {
        let alert = NSAlert()
        alert.messageText = reason
        alert.informativeText = guidance
        alert.addButton(withTitle: disconnectInstallationID == nil ? "好" : "取消")
        if disconnectInstallationID != nil { alert.addButton(withTitle: "断开会话") }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn, let disconnectInstallationID {
            Task { await engine.disconnectController(installationID: disconnectInstallationID) }
        }
    }

    private func makeWindow(title: String, content: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The host no longer registers with the access key (D-10).
        LegacyAccessKey.remove(for: .host)
        // Signed out, it opens the sign-in window; signed in, it registers in the background (DKS-510).
        onboarding.launch()
        updates.start()
        diagnostics.startCheckpointing { [weak self] in
            guard let self else { return nil }
            return engine.sessionDiagnosticsText
        }
    }

    func connect() {
        let address = serverAddress
        signaling.connect(engine: engine, name: identity.name, installationID: identity.id) {
            SignalingSocket(serverAddress: address, logSubsystem: "com.dkeepersun.macdesktop.host")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        diagnostics.startClosing()
        Task {
            await signaling.shutdown(engine: engine)
            await diagnostics.finishPendingWork(sessionStatistics: engine.sessionDiagnosticsText)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
