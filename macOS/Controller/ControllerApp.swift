import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @NSApplicationDelegateAdaptor(ControllerAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var serverAddressOverride = ServerAddress.override()
    @State private var focusedSessionWindow: SessionWindow?

    private var controller: ControllerSessionEngine { appDelegate.controller }
    private var account: AccountSignIn { appDelegate.account }
    private var video: WebRTCVideo { appDelegate.video }
    private var updates: ControllerUpdates { appDelegate.updates }

    var body: some Scene {
        Group {
            // The first window scene is the one that opens at launch (DKS-509).
            signInWindow
            mainWindow
            settings
        }
        .commands {
            SessionCommands(controller: controller, window: focusedSessionWindow)
            CommandGroup(replacing: .appInfo) {
                Button("关于 MacDesktop Controller") { AppAboutPanel.show() }
                Button("检查更新…", action: updates.checkForUpdates)
                    .disabled(!updates.canCheckForUpdates)
                    .help(updates.unavailableReason ?? "")
                Button("导出诊断信息…", action: exportDiagnostics)
                Button(AppUninstall.menuTitle(for: .controller), action: appDelegate.uninstall)
            }
            CommandGroup(after: .help) {
                Button("导出诊断信息…", action: exportDiagnostics)
            }
        }
    }

    private var isReady: Bool { controller.startupPhase == .ready }
    /// The one of the sign-in window and the main window that belongs on screen (DKS-509).
    private var shownWindow: ControllerWindow { controller.startupPhase.window }

    private static func id(of window: ControllerWindow) -> String {
        switch window {
        case .signIn: "signIn"
        case .main: "controller"
        }
    }

    /// Run by each of the two windows when it appears and whenever `shownWindow` changes. A window that does not
    /// belong on screen opens the other one first and only then closes itself, so a window is always open and the
    /// app does not quit in between. The sign-in window also closes the session window: the session ended with
    /// the credential (DKS-509).
    private func keepOnlyShownWindow(asking window: ControllerWindow) {
        guard !appDelegate.isTerminating else { return }
        guard shownWindow == window else {
            openWindow(id: Self.id(of: shownWindow))
            dismissWindow(id: Self.id(of: window))
            return
        }
        if window == .signIn { appDelegate.sessionWindow?.close() }
    }

    /// Signs in and registers before anything else (DKS-509). Neither window is in the「窗口」menu, so only
    /// `keepOnlyShownWindow` opens them.
    private var signInWindow: some Scene {
        Window("登录", id: Self.id(of: .signIn)) {
            ControllerSignInWindow(controller: controller, account: account, updates: updates,
                                   serverAddress: serverAddressOverride, saveServerAddress: saveServerAddress)
                .onAppear {
                    controller.connect(to: ServerAddress.resolve(override: serverAddressOverride))
                    keepOnlyShownWindow(asking: .signIn)
                }
                .onChange(of: shownWindow) { keepOnlyShownWindow(asking: .signIn) }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.presented)
        .commandsRemoved()
        .onChange(of: shownWindow) { _, shown in
            // Also when neither window is open, for example only the session window: open the one that belongs
            // on screen. Network loss in the main window keeps it (DKS-509).
            guard !appDelegate.isTerminating else { return }
            openWindow(id: Self.id(of: shown))
        }
    }

    private var mainWindow: some Scene {
        Window("控制端", id: "controller") {
            ControllerMainWindow(controller: controller, account: account, connect: connect,
                                 restartForKeyboardCapture: appDelegate.restartForKeyboardCapture)
                .onAppear { keepOnlyShownWindow(asking: .main) }
                .onChange(of: shownWindow) { keepOnlyShownWindow(asking: .main) }
        }
        .defaultSize(width: 660, height: 520)
        .windowResizability(.contentMinSize)
        // Launch opens the sign-in window; the main window follows once registered.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .onChange(of: controller.hasRestoredSessionWindowRequest) {
            if !appDelegate.isTerminating, controller.takeRestoredSessionWindowRequest() {
                showSessionWindow()
            }
        }
    }

    private var settings: some Scene {
        Settings {
            if isReady {
                ControllerSettingsView(controller: controller, preferences: appDelegate.preferences, account: accountSettings,
                                       rename: renameController)
            } else {
                // Before signing in, the settings hold only the Go service address (DKS-509).
                ServerAddressSettings(controller: controller, serverAddress: serverAddressOverride, save: saveServerAddress)
                    .frame(width: 440)
            }
        }
    }

    /// Saves the Go service address the sign-in window or the settings before sign-in edited. Saving the same
    /// address again after a failed registration tries again.
    private func saveServerAddress(_ newAddress: String) {
        if !applyServerAddress(newAddress) { controller.retryConnection() }
    }

    /// Keeps the address the user typed and registers there. Returns false when it did not change.
    @discardableResult
    private func applyServerAddress(_ newAddress: String, retryRejectedRegistration: Bool = false) -> Bool {
        let trimmed = newAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let changed = trimmed != serverAddressOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        ServerAddress.saveOverride(trimmed, replacing: serverAddressOverride)
        serverAddressOverride = trimmed
        controller.connect(to: ServerAddress.resolve(override: trimmed), retryRejectedRegistration: retryRejectedRegistration)
        return changed
    }

    /// Saving the address in the settings also tries again after a refused registration, as 「保存」 did before the
    /// name and the address were saved apart (DKS-546).
    private var accountSettings: AccountServerSettings {
        AccountServerSettings(serverAddress: serverAddressOverride, controller: controller,
                              account: appDelegate.account) { newAddress in
            applyServerAddress(newAddress, retryRejectedRegistration: true)
        }
    }

    /// The name the next registration sends; 「通用」 saves it when it is committed, not while it is typed (DKS-546).
    private func renameController(_ name: String) {
        UserDefaults.standard.set(name, forKey: "controllerName")
        controller.name = name
    }

    private func connect(_ host: Device) {
        Task {
            if (try? await controller.requestSession(with: host)) == true {
                showSessionWindow()
            }
        }
    }

    private func showSessionWindow() {
        if let window = appDelegate.sessionWindow {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let controller = controller
        let window = SessionWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540), controller: controller,
                                   preferences: appDelegate.preferences)
        let presentation = window.presentation
        window.applyFramePreference(autosaveName: "会话")
        // Back to the host list before the window goes, so closing it never quits the app. After the sign-in
        // went away that is the sign-in window instead (DKS-509).
        window.onUserClose = {
            if !appDelegate.isTerminating { openWindow(id: Self.id(of: shownWindow)) }
        }
        window.onKeyChanged = { [weak window] isKey in
            if isKey {
                focusedSessionWindow = window
            } else if focusedSessionWindow === window {
                focusedSessionWindow = nil
            }
        }
        window.installContent(
            SessionWindowContent(
                controller: controller, video: video, presentation: presentation,
                // Like the red button: back to the host list first (DKS-543). A session that ends leaves the window
                // open; besides these two, only the sign-in going away closes it (DKS-595).
                closeWindow: { [weak window] in window?.performClose(nil) }
            ) {
                WebRTCVideoView(video: video)
            } permissions: {
                ControllerPermissionRows(controller: controller, inSession: true,
                                         restartForKeyboardCapture: appDelegate.restartForKeyboardCapture)
            }
        )
        appDelegate.sessionWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private func exportDiagnostics() {
        guard !appDelegate.isTerminating else { return }
        appDelegate.diagnostics.exportToDesktop(
            sessionStatistics: controller.sessionDiagnosticsText,
            appStatus: controller.diagnosticAppStatus(preferences: appDelegate.preferences),
            serverAddress: ServerAddress.resolve(override: serverAddressOverride)
        )
    }
}

@MainActor
private final class ControllerAppDelegate: NSObject, NSApplicationDelegate {
    private static let resumeHostArgument = "--resume-host"
    private static let resumeHostKey = "resumeHostAfterLastWindowClosed"
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    let video: WebRTCVideo
    let diagnostics: DiagnosticExporter
    let preferences: ControllerPreferences
    let updates: ControllerUpdates
    var sessionWindow: SessionWindow?
    private var powerObservers: [any NSObjectProtocol] = []
    private enum Termination { case running, closingLastWindow, quitting, ready }
    private var termination = Termination.running
    var isTerminating: Bool { termination != .running }

    override init() {
        let video = WebRTCVideo()
        let diagnostics = DiagnosticExporter(role: .controller)
        self.video = video
        self.diagnostics = diagnostics
        let defaults = UserDefaults.standard
        let identity = InstallationIdentity(name: defaults.string(forKey: "controllerName"))
        let preferenceKey = "keyboardCapturePreferred"
        let clipboardPreferenceKey = "clipboardSyncEnabled"
        let videoPriorityKey = "sessionVideoPriority"
        defaults.register(defaults: [preferenceKey: true, clipboardPreferenceKey: true])
        let preferences = ControllerPreferences(defaults: defaults)
        self.preferences = preferences

        let savedHostID = defaults.string(forKey: Self.resumeHostKey)
        defaults.removeObject(forKey: Self.resumeHostKey)
        let arguments = ProcessInfo.processInfo.arguments
        let requestedHostID = arguments.firstIndex(of: Self.resumeHostArgument).flatMap {
            arguments.dropFirst($0 + 1).first
        }
        // The engine keeps the sign-in on the address it connects to (`connect(to:)`).
        let account = AccountSignIn(
            device: AccountDevice(role: .controller, installationID: identity.id, name: identity.name),
            serverAddress: ServerAddress.resolve(override: ServerAddress.override()),
            storage: KeychainDeviceCredentialStore(for: .controller)
        )
        self.account = account
        let controller = ControllerSessionEngine(
            name: identity.name, installationID: identity.id,
            makePeer: WebRTCSessionFactory(video: video, relayOnly: { preferences.forcesTURNRelay }).makePeer,
            account: account,
            keyboardCapturePreferred: defaults.bool(forKey: preferenceKey),
            saveKeyboardCapturePreference: { defaults.set($0, forKey: preferenceKey) },
            savedHostID: savedHostID, resumeHostID: requestedHostID,
            renderIntervalSeconds: { video.renderIntervalSeconds },
            diagnosticDebugLog: diagnostics.debugLog,
            clipboard: SystemClipboard.general,
            fileTransfers: Self.fileTransfers(for: preferences),
            clipboardSyncEnabled: defaults.bool(forKey: clipboardPreferenceKey),
            saveClipboardSyncPreference: { defaults.set($0, forKey: clipboardPreferenceKey) },
            hostHistoryDefaults: defaults,
            sharedHostCodes: KeychainShareCodeStore<SharedHostCodes>(for: .controller),
            sessionSettings: preferences.session,
            videoPriority: defaults.string(forKey: videoPriorityKey).flatMap(SessionVideoPriority.init(rawValue:)) ?? .quality,
            saveVideoPriority: { defaults.set($0.rawValue, forKey: videoPriorityKey) }
        )
        self.controller = controller
        updates = ControllerUpdates(
            publicKey: Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            updater: SparkleControllerUpdater(), inSession: { controller.state.active }
        )
        super.init()
        preferences.onChange = { [weak controller, weak preferences] in
            guard let controller, let preferences else { return }
            controller.sessionSettings = preferences.session
            controller.fileTransfers = Self.fileTransfers(for: preferences)
        }
        video.onPictureReadyChanged = { [weak controller] ready in controller?.setSessionPictureReady(ready) }
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose),
                                               name: NSWindow.willCloseNotification, object: nil)
        let workspace = NSWorkspace.shared
        let notifications = workspace.notificationCenter
        powerObservers = [
            notifications.addObserver(forName: NSWorkspace.willSleepNotification, object: workspace, queue: .main) {
                [weak controller] _ in
                MainActor.assumeIsolated { controller?.systemWillSleep() }
            },
            notifications.addObserver(forName: NSWorkspace.didWakeNotification, object: workspace, queue: .main) {
                [weak controller] _ in
                MainActor.assumeIsolated { controller?.systemDidWake() }
            },
        ]
    }

    private static func fileTransfers(for preferences: ControllerPreferences) -> FileTransferConfiguration {
        let folder = preferences.receivingFolder.map { LocalReceivingFolder(directory: $0, owner: .controller) }
            ?? LocalReceivingFolder.standard(for: .controller)
        return FileTransferConfiguration(receivingFolder: folder,
                                         confirmationThresholdBytes: preferences.largeFileConfirmationBytes,
                                         confirmLargeFiles: FileTransferConfirmation.ask)
    }

    func restartForKeyboardCapture() {
        let arguments = controller.sessionHostID.map { [Self.resumeHostArgument, $0] } ?? []
        AppRelaunch.restart(arguments: arguments)
    }

    /// 「卸载 MacDesktop Controller…」 (DKS-594): `UninstallSequence` closes the windows first, as the host does, so the
    /// main window does not show the sign-in as the controller signs out (DKS-600), and keeps a downloaded update
    /// from relaunching the controller. Then it ends the session and signs out, `AppUninstaller` removes what the
    /// controller keeps and moves it to the Trash, and the controller exits without writing anything again.
    func uninstall() {
        guard !isTerminating, ConfirmationAlert.confirm(AppUninstall.makeAlert(role: .controller)) else { return }
        // Quitting: closing the last window does not quit the controller, and no window opens the other one.
        termination = .quitting
        diagnostics.startClosing()
        let sequence = UninstallSequence(
            closeWindows: { NSApp.windows.filter { $0.isVisible || $0.isMiniaturized }.forEach { $0.close() } },
            stopUpdates: { [updates] in updates.prepareToTerminate() },
            signOut: { [controller] in
                await controller.signOut()
                _ = await controller.shutdown(afterLastWindowClosed: false)
            },
            finishPendingWork: { [diagnostics] in await diagnostics.finishPendingWork() },
            uninstaller: .system(role: .controller)
        )
        Task {
            await sequence.run()
            // Not `terminate`: quitting would save the host to resume and the diagnostics again.
            exit(0)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        diagnostics.startCheckpointing { [weak self] in
            guard let self else { return nil }
            return controller.sessionDiagnosticsText
        }
        updates.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        powerObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard !isTerminating else { return false }
        termination = .closingLastWindow
        diagnostics.startClosing()
        // AppKit's termination run loop can block main-actor cleanup started from the main queue.
        Task {
            await prepareToTerminate(afterLastWindowClosed: true)
            termination = .ready
            sender.terminate(nil)
        }
        return false
    }

    @objc private func windowWillClose(_ notification: Notification) {
        // The session window itself ends the session as it closes.
        guard !isTerminating, let window = notification.object as? NSWindow, window === sessionWindow else { return }
        sessionWindow?.onKeyChanged(false)
        controller.handleSessionShortcut = { _ in false }
        sessionWindow = nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch termination {
        case .ready: return .terminateNow
        case .closingLastWindow: return .terminateCancel
        case .quitting: return .terminateLater
        case .running: break
        }
        termination = .quitting
        diagnostics.startClosing()
        Task {
            await prepareToTerminate(afterLastWindowClosed: false)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func prepareToTerminate(afterLastWindowClosed: Bool) async {
        updates.prepareToTerminate()
        let hostID = await controller.shutdown(afterLastWindowClosed: afterLastWindowClosed)
        UserDefaults.standard.set(hostID, forKey: Self.resumeHostKey)
        await diagnostics.finishPendingWork(sessionStatistics: controller.sessionDiagnosticsText)
    }
}
