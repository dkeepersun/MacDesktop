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
    @State private var showsPermissions = false
    @State private var focusedSessionWindow: SessionWindow?
    @State private var addsShareCode = false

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
            ControllerSignInWindow(controller: controller, account: account, serverAddress: serverAddressOverride,
                                   saveServerAddress: saveServerAddress)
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
            VStack(spacing: 0) {
                serverStatusRow
                Divider()
                accountRow
                Divider()
                permissionPanel
                Divider()
                hostCards
                if case .disconnected = controller.state {
                    Divider()
                    Text(controller.state.label)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(10)
                }
            }
            .frame(minWidth: 360, minHeight: 300)
            .onAppear { keepOnlyShownWindow(asking: .main) }
            .onChange(of: shownWindow) { keepOnlyShownWindow(asking: .main) }
        }
        .defaultSize(width: 660, height: 400)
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

    private var accountRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let signedIn = account.credential {
                Text(verbatim: "账号 \(signedIn.email)")
                    .font(.callout)
                    .lineLimit(1)
                    .help(signedIn.email)
                Spacer(minLength: 0)
                Button("退出登录") { ControllerAccountText.signOut(controller) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    /// The account's host list arrived and it is empty, rather than not having arrived yet.
    private var signedInAndConnected: Bool {
        guard account.credential != nil, case .connected = controller.serverStatus else { return false }
        return true
    }

    private var settings: some Scene {
        Settings {
            if isReady {
                ControllerSettingsView(controller: controller, preferences: appDelegate.preferences, account: accountSettings)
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

    private var accountSettings: AccountServerSettings {
        AccountServerSettings(
            name: controller.name, serverAddress: serverAddressOverride, controller: controller,
            account: appDelegate.account
        ) { name, newAddress in
            UserDefaults.standard.set(name, forKey: "controllerName")
            controller.name = name
            applyServerAddress(newAddress, retryRejectedRegistration: true)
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
                reconnectEnded: { [weak window] in
                    guard !appDelegate.isTerminating else { return }
                    openWindow(id: Self.id(of: shownWindow))
                    window?.close()
                }
            ) {
                WebRTCVideoView(video: video)
            } permissions: {
                permissionRows(inSession: true)
            }
        )
        appDelegate.sessionWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private func exportDiagnostics() {
        guard !appDelegate.isTerminating else { return }
        let accessibility: PermissionStatus = controller.accessibilityGranted ? .enabled : .disabled
        appDelegate.diagnostics.exportToDesktop(
            sessionStatistics: controller.sessionDiagnosticsText,
            permissions: [
                "辅助功能：\(accessibility.label)",
                "键盘捕获：\(controller.keyboardCaptureStatus.label)",
            ],
            serverAddress: ServerAddress.resolve(override: serverAddressOverride)
        )
    }

    private var serverStatusRow: some View {
        let (color, message) = switch controller.serverStatus {
        case let .connected(host): (Color.green, "已连接 \(host)")
        case .reconnecting: (Color.yellow, "正在重新连接…")
        case let .failed(reason): (Color.red, "连不上：\(reason.localizedDescription)")
        }
        return HStack(spacing: 8) {
            statusDot(color)
            Text(message)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .help(message)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private var hasPermissionIssue: Bool {
        !controller.accessibilityGranted || controller.keyboardCaptureStatus == .captureFailed
    }

    private var permissionPanel: some View {
        DisclosureGroup(isExpanded: $showsPermissions) {
            permissionRows(inSession: false)
                .padding(.vertical, 8)
        } label: {
            HStack(spacing: 8) {
                statusDot(hasPermissionIssue ? .red : .green)
                Text(hasPermissionIssue ? "权限需要处理" : "权限正常")
                    .font(.callout)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .onChange(of: hasPermissionIssue, initial: true) { _, hasIssue in showsPermissions = hasIssue }
    }

    private var hostCards: some View {
        VStack(spacing: 0) {
            if signedInAndConnected {
                shareCodeRow
                Divider()
            }
            hostList
        }
        .sheet(isPresented: $addsShareCode) {
            AddShareCodeSheet { code in controller.addShareCode(code) }
        }
    }

    /// Adding a host another user shared (DKS-508): only after signing in, like everything else.
    private var shareCodeRow: some View {
        HStack(spacing: 8) {
            if let notice = controller.shareCodeNotice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                Button("知道了", action: controller.dismissShareCodeNotice)
                    .buttonStyle(.link)
            } else if !controller.pendingShareCodes.isEmpty {
                ProgressView().controlSize(.small)
                Text("正在添加别人分享的主机…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("用分享码添加主机…") { addsShareCode = true }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var hostList: some View {
        Group {
            if controller.hosts.isEmpty {
                ContentUnavailableView {
                    Label("暂无主机", systemImage: "desktopcomputer")
                } description: {
                    Text(signedInAndConnected ? "在 Mac mini 上安装主机并登录同一账号。"
                         : "主机连接到同一 Go 服务后会出现在这里。")
                } actions: {
                    SettingsLink { Text("打开设置") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 60)) { timeline in
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 12)], spacing: 12) {
                            ForEach(controller.hosts, id: \.installationID) { host in
                                hostCard(host, at: timeline.date)
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func hostCard(_ host: Device, at date: Date) -> some View {
        let activity = controller.hostActivity(for: host)
        let hostStatus = controller.hostCardStatus(for: host)
        let serverReady = switch controller.serverStatus {
        case .connected: true
        case .reconnecting, .failed: false
        }
        return HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(host.online ? Color.accentColor : .secondary)
                .frame(width: 36, height: 36)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .help(host.name)
                    if host.shared {
                        Text("别人分享")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                            .help("这台主机属于另一个账号，是对方用分享码分享给你的。")
                    }
                }
                HStack(spacing: 6) {
                    statusDot(host.online ? .green : .gray)
                    Text(activity.statusLabel(online: host.online, at: date))
                    if !hostStatus.isEmpty {
                        Text(hostStatus.map(\.label).joined(separator: " · "))
                            .foregroundStyle(.orange)
                    }
                }
                .help(hostStatus.map(\.hint).joined(separator: "\n"))
                if let first = hostStatus.first {
                    Text(first.hint)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let lastConnected = activity.lastConnected {
                    Text("上次连接 \(lastConnected.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("尚未连接")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("连接") {
                Task {
                    if (try? await controller.requestSession(with: host)) == true {
                        showSessionWindow()
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!serverReady || !host.online || controller.state == .reconnecting ||
                      hostStatus.contains(where: \.blocksConnecting) ||
                      (controller.state.active && controller.sessionHostID != host.installationID))
            .accessibilityLabel("连接 \(host.name)")
            if host.shared {
                Button("移除") { removeSharedHost(host) }
                    .help("不再使用这台别人分享的主机，同时删掉存着的分享码")
                    .accessibilityLabel("移除别人分享的 \(host.name)")
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary)
                .allowsHitTesting(false)
        }
    }

    private func removeSharedHost(_ host: Device) {
        let alert = NSAlert()
        alert.messageText = "移除「\(host.name)」？"
        alert.informativeText = "会结束和它的会话，并删掉存着的分享码。之后要再输入分享码才能使用。"
        alert.addButton(withTitle: "移除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        controller.removeSharedHost(host)
    }

    private func statusDot(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }

    private func permissionRows(inSession: Bool) -> some View {
        let forwardingLabel = controller.keyboardCaptureActive ? "转发中" : "转发已关闭"
        let captureStatus = controller.keyboardCaptureStatus
        let permissionStatus = !inSession && captureStatus == .disabled ? .sessionOnly : captureStatus
        return VStack(alignment: .leading, spacing: 6) {
            PermissionRow("辅助功能", status: controller.accessibilityStatus) {
                HStack(spacing: 6) {
                    ForEach(controller.accessibilityActions, id: \.self) { action in
                        if action == .authorize {
                            if !inSession { authorizeAccessibility(action.label) }
                        } else {
                            Button(action.label) {
                                Task { await controller.resetAccessibility() }
                            }
                            .accessibilityLabel("重置并重新授权辅助功能")
                        }
                    }
                }
                .disabled(controller.accessibilityResetInProgress)
            }
            PermissionRow("键盘截获", status: permissionStatus) {
                if inSession && !controller.accessibilityGranted {
                    authorizeAccessibility("授权辅助功能")
                } else if controller.keyboardCaptureNeedsRestart {
                    Button(PermissionAction.restart.label + "控制端") {
                        appDelegate.restartForKeyboardCapture()
                    }
                    .disabled(controller.accessibilityResetInProgress)
                } else if inSession {
                    HStack(spacing: 6) {
                        Text("⌃⌥⌘⎋")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Button {
                            controller.setKeyboardCapture(!controller.keyboardCaptureActive)
                        } label: {
                            Label(forwardingLabel, systemImage: controller.keyboardCaptureActive ? "keyboard.fill" : "keyboard")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!controller.keyboardCaptureAvailable)
                        .help("切换键盘转发")
                        .accessibilityHint("也可同时按下控制键、选项键、命令键和退出键切换键盘转发")
                    }
                } else if controller.keyboardCaptureAvailable {
                    Text(forwardingLabel).foregroundStyle(.secondary)
                }
            }
            if let message = controller.accessibilityResetResult?.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func authorizeAccessibility(_ title: String) -> some View {
        Button(title) { controller.requestAccessibility() }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("授权辅助功能")
            .disabled(controller.accessibilityResetInProgress)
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
            name: identity.name, installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer,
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The controller no longer registers with the access key (D-10).
        LegacyAccessKey.remove(for: .controller)
        diagnostics.startCheckpointing { [weak self] in
            guard let self else { return nil }
            return controller.sessionDiagnosticsText
        }
        updates.start()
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

/// Asks for a share code someone gave you (DKS-508). The host it unlocks appears in the list, marked as shared.
private struct AddShareCodeSheet: View {
    let add: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("用分享码添加主机").font(.headline)
            Text("输入别人在主机设置里生成的分享码。添加后，你能连接并控制那一台主机，看不到对方账号里的其他设备。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("分享码", text: $code, prompt: Text(verbatim: "XXXX-XXXX-XXXX"))
                .font(.body.monospaced())
                .onSubmit(submit)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("添加", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func submit() {
        add(code)
        dismiss()
    }
}
