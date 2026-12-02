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
                        showAccount: startup.showAccount,
                        showSessionRecovery: startup.showSessionRecovery,
                        disconnect: startup.engine.disconnectFromMenu,
                        exportDiagnostics: startup.exportDiagnostics,
                        showSettings: startup.showSettings,
                        uninstall: startup.uninstall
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
    private let setupScroll = HostSetupScroll()
    /// The setup window's steps, last measured: its height follows them.
    private var setupContentHeight: CGFloat?
    /// The steps' height the window was last fitted to, which `HostWindowLayout.setupFrame` compares with.
    private var setupFittedContentHeight: CGFloat?
    /// The user dragged the setup window's height: the app no longer shrinks it (DKS-592).
    private var setupHeightUserSized = false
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
                                                        engine: engine,
                                                        signOut: { [weak self] in self?.signOut() },
                                                        showSetup: { [weak self] in self?.showSetup() }))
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
        // Signing out to uninstall opens no window (DKS-594).
        guard !isTerminating else { return }
        if guide == nil {
            let content = HostWindowLayout.setupView(
                HostSetup(onboarding: onboarding, engine: engine, account: account, signaling: signaling,
                          loginItem: loginItem, autoLogin: autoLogin, screenLockSetting: screenLockSetting,
                          legacyApp: legacyApp, updates: updates,
                          changeServerAddress: { [weak self] in self?.changeServerAddress(to: $0) },
                          signInAgain: { [weak self] in self?.signInAgain() },
                          signOut: { [weak self] in self?.signOut() }),
                scroll: setupScroll,
                contentHeightChanged: { [weak self] in self?.fitSetupWindow(toContentHeight: $0) }
            )
            guide = makeWindow(title: "设置主机", content: content, resizesVertically: true)
            guide?.delegate = self
            if let setupContentHeight { fitSetupWindow(toContentHeight: setupContentHeight) }
            guide?.center()
        }
        bringToFront(guide)
    }

    /// The menu's account row: the setup window, scrolled to step 1, which signs out (DKS-585).
    func showAccount() {
        showSetup()
        setupScroll.showAccount()
    }

    /// The window follows its steps as they open and fold, as `HostWindowLayout.setupFrame` says: up to
    /// `HostWindowLayout.setupMaxFittedHeight` and the screen's visible area, without undoing the height the user
    /// dragged; taller steps scroll.
    private func fitSetupWindow(toContentHeight contentHeight: CGFloat) {
        setupContentHeight = contentHeight
        guard let guide, let visibleFrame = (guide.screen ?? NSScreen.main)?.visibleFrame else { return }
        let previous = setupFittedContentHeight
        setupFittedContentHeight = contentHeight
        let titleBarHeight = guide.frame.height - guide.contentRect(forFrameRect: guide.frame).height
        let frame = HostWindowLayout.setupFrame(
            guide.frame, titleBarHeight: titleBarHeight, contentHeight: contentHeight, previousContentHeight: previous,
            visibleFrame: visibleFrame, userSizedHeight: setupHeightUserSized
        )
        if frame != guide.frame { guide.setFrame(frame, display: true) }
    }

    /// Only the user resizes a window live: once they dragged the setup window's height, the app keeps it.
    func windowDidEndLiveResize(_ notification: Notification) {
        if let guide, notification.object as? NSWindow === guide { setupHeightUserSized = true }
    }

    /// The one way the user signs out: step 1 of the setup window and 「账号」 in the settings (DKS-585).
    func signOut() {
        guard HostSignOut.confirm() else { return }
        // Signed out, `onboarding` opens the setup window at the sign-in step.
        Task { await signaling.signOut(engine: engine) }
    }

    /// 「卸载 MacDesktop Host…」 (DKS-594): signs out as 「退出登录」 does, so the share code ends and the host goes
    /// offline, also when the Go service cannot be reached, which the alert says, as it says when the host is not
    /// signed in (DKS-600). `UninstallSequence` closes the windows and stops a downloaded update from installing
    /// first; then `AppUninstaller` removes what the host keeps and moves it to the Trash, and the host exits without
    /// writing anything again.
    func uninstall() {
        guard !isTerminating else { return }
        let signOut = UninstallSignOut(credential: account.credential, connectionState: signaling.connectionState)
        guard ConfirmationAlert.confirm(AppUninstall.makeAlert(role: .host, signOut: signOut)) else { return }
        isTerminating = true
        loginItemStatusTask?.cancel()
        diagnostics.startClosing()
        let sequence = UninstallSequence(
            closeWindows: { [windows] in windows.forEach { $0.close() } },
            stopUpdates: { [updates] in updates.stopForUninstall() },
            signOut: { [signaling, engine] in
                await signaling.signOut(engine: engine)
                await signaling.shutdown(engine: engine)
            },
            finishPendingWork: { [diagnostics] in await diagnostics.finishPendingWork() },
            uninstaller: .system(role: .host)
        )
        Task {
            await sequence.run()
            // Not `terminate`: quitting would write the diagnostics and the windows' state again.
            exit(0)
        }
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
        let alert = HostSessionRecovery.makeAlert(reason: reason, guidance: guidance,
                                                  offersDisconnect: disconnectInstallationID != nil)
        guard let disconnectInstallationID else {
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }
        if ConfirmationAlert.confirm(alert) {
            Task { await engine.disconnectController(installationID: disconnectInstallationID) }
        }
    }

    /// `resizesVertically`: the user drags the height, between the content's minimum and maximum, and the width
    /// stays; the app sets the height (`fitSetupWindow`) rather than SwiftUI.
    private func makeWindow(title: String, content: some View, resizesVertically: Bool = false) -> NSWindow {
        let controller = NSHostingController(rootView: content)
        if resizesVertically { controller.sizingOptions = [.minSize, .maxSize] }
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = resizesVertically ? [.titled, .closable, .miniaturizable, .resizable]
                                             : [.titled, .closable, .miniaturizable]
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
