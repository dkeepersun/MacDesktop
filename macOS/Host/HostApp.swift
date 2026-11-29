import AppKit
import HostCore
import Observation
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra {
            HostWindowLayout.menuPanel(
                VStack(alignment: .leading, spacing: 12) {
                    // The session row counts whole minutes (DKS-276).
                    TimelineView(.animation(minimumInterval: 60, paused: startup.engine.menuIcon != .active)) { _ in
                        let status = startup.engine.menuStatus(goService: startup.signaling.connectionState)
                        VStack(alignment: .leading, spacing: 8) {
                            statusRow("Go 服务", status.goService)
                            statusRow("权限", status.permissions, defaultAction: .openPermissions)
                            statusRow("当前会话", status.session)
                            if let notice = status.displayAdjustment {
                                Text(verbatim: notice).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Divider()
                    FileTransferRows(presentation: startup.engine.transferPresentation,
                                     cancel: startup.engine.cancelFileTransfer)
                        .frame(maxWidth: 360, alignment: .leading)
                    if let notice = startup.engine.transferPresentation.notice {
                        Text(verbatim: notice).foregroundStyle(.secondary)
                    }
                    HostPermissionRows(engine: startup.engine)
                    Divider()
                    if let signedIn = startup.account.credential {
                        Text(verbatim: "账号：\(signedIn.email)").foregroundStyle(.secondary)
                        Button("退出登录", action: startup.signOut)
                    } else {
                        Button("登录账号…", action: startup.showSetup)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        if startup.engine.canDisconnectSession {
                            let installationID = startup.engine.menuDisconnectControllerInstallationID
                            Button("断开会话") { startup.engine.disconnectFromMenu(installationID: installationID) }
                        }
                    }
                    Button("导出诊断信息…", action: startup.exportDiagnostics)
                    Button("设置…") { startup.showSettings() }
                    Button("关于主机") { AppAboutPanel.show() }
                    Button("退出主机") { NSApp.terminate(nil) }
                }
            )
        } label: {
            startup.engine.menuIcon.label
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder private func statusRow(
        _ title: String, _ row: HostMenuStatus.Row, defaultAction: HostMenuStatus.Action? = nil
    ) -> some View {
        let action = row.action ?? defaultAction
        let label = HStack(spacing: 8) {
            Circle()
                .fill(row.action == nil ? Color.green : Color.red)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(title).fixedSize()
            Text(row.detail).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if action != nil {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .frame(maxWidth: 360, alignment: .leading)

        if let action {
            let (hint, perform): (String, () -> Void) = switch action {
            case .retryGoService: ("重新连接 Go 服务", startup.connect)
            case .openSettings: ("打开主机设置", startup.showSettings)
            case .openPermissions: ("打开权限设置", startup.showSetup)
            case .openSignIn: ("登录账号", startup.showSetup)
            case .showSessionRecovery(let guidance, let disconnectInstallationID):
                ("查看会话恢复方法", {
                    startup.showSessionRecovery(
                        reason: row.detail, guidance: guidance, disconnectInstallationID: disconnectInstallationID
                    )
                })
            }
            Button(action: perform) { label }
                .buttonStyle(.plain)
                .accessibilityHint(hint)
        } else {
            label
        }
    }
}

private extension HostMenuIcon {
    var label: some View {
        let (symbol, color, description): (String, NSColor?, String) = switch self {
        case .idle: ("display", nil, "主机，空闲")
        case .connecting: ("hourglass", .systemYellow, "主机，正在连接会话")
        case .active: ("play.display", .systemRed, "主机，会话进行中")
        case .error: ("exclamationmark.triangle.fill", .systemOrange, "主机，会话出错")
        }
        return menuBarImage(symbol: symbol, color: color).accessibilityLabel(description)
    }

    private func menuBarImage(symbol: String, color: NSColor?) -> Image {
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else {
            return Image(systemName: "display")
        }
        if let color, let colored = image.withSymbolConfiguration(.init(paletteColors: [color])) {
            colored.isTemplate = false
            return Image(nsImage: colored).renderingMode(.original)
        }
        return Image(nsImage: image).renderingMode(.template)
    }
}

private struct HostSettings: View {
    let signaling: HostSignaling
    let loginItem: HostLoginItemSettings
    @State var accessKey: String
    @State private var saveFailed = false
    let reconnect: () -> Void

    var body: some View {
        Form {
            SecureField("访问密钥", text: $accessKey)
            if let error = signaling.accessKeyError {
                Text(error).foregroundStyle(.red)
            }
            if saveFailed {
                Text("无法保存访问密钥。").foregroundStyle(.red)
            }
            Button("保存") {
                saveFailed = !signaling.saveAccessKey(accessKey, reconnect: reconnect)
            }
            HostLoginItemRows(loginItem: loginItem)
        }
        .padding()
        .frame(width: 440)
    }
}

/// The setup window: shown on first launch, while signed out or missing a permission, and from the menu.
private struct HostSetup: View {
    let engine: HostSessionEngine
    let account: AccountSignIn
    let signaling: HostSignaling
    let loginItem: HostLoginItemSettings
    let autoLogin: HostAutoLogin
    let screenLockSetting: HostScreenLockSetting
    let signOut: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            section("1. 权限", done: !engine.permissions.requiresGuidance) {
                HostPermissionRows(engine: engine)
            }
            section("2. 账号", done: account.credential != nil) {
                if let signedIn = account.credential {
                    HStack {
                        Text(verbatim: "已登录 \(signedIn.email)")
                        Spacer()
                        Button("退出登录", action: signOut)
                    }
                    Text(Self.signOutNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("用机主邀请你的账号登录。Go 服务上还没有账号时，选「注册新账号」并填机主设置码。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    switch signaling.signInNotice {
                    case .usingAccessKey:
                        Text("现在用访问密钥连接，可以先不登录。登录后，只有登录同一账号的控制端能看到这台主机；以后要改回访问密钥，得先请机主在管理台移除这台主机。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .offline:
                        Text("主机现在离线，重新登录后自动上线。要改用访问密钥，请机主先在管理台移除这台主机，然后重新启动主机。")
                            .font(.caption)
                            .foregroundStyle(.red)
                    case .accountRequired:
                        Text("这台主机之前登录过账号，Go 服务不再接受它的访问密钥。请重新登录；要改用访问密钥，请机主先在管理台移除这台主机，然后重新启动主机。")
                            .font(.caption)
                            .foregroundStyle(.red)
                    case nil:
                        EmptyView()
                    }
                    AccountSignInForm(account)
                        .frame(minHeight: 220)
                }
            }
            section("3. 开机自动启动", done: loginItem.isEnabled) {
                HostLoginItemRows(loginItem: loginItem)
            }
            section("4. 开机自动登录", done: autoLogin.isEnabled) {
                Text(autoLogin.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let title = autoLogin.settingsButtonTitle {
                    Button(title, action: autoLogin.openSettings)
                }
            }
            section("5. 不自动锁屏", done: screenLockSetting.isOff) {
                Text(screenLockSetting.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let title = screenLockSetting.settingsButtonTitle {
                    Button(title, action: screenLockSetting.openSettings)
                }
            }
            if !engine.permissions.requiresGuidance, account.credential != nil, loginItem.isEnabled,
               signaling.connectionState == .connected {
                Label("主机已就绪，控制端登录同一账号即可连接。", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }

    static let signOutNote = "退出登录后主机会离线，不会自动改用访问密钥。要改用访问密钥，请机主先在管理台移除这台主机。"

    @ViewBuilder private func section(
        _ title: String, done: Bool, @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(done ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
                Text(title).font(.headline)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(done ? "已完成" : "未完成")
            content()
        }
    }
}

/// The launch-at-login switch, shared by the setup and settings windows.
private struct HostLoginItemRows: View {
    let loginItem: HostLoginItemSettings

    var body: some View {
        let approval = loginItem.approvalPrompt
        Toggle("开机自动启动", isOn: Binding(get: { loginItem.isEnabled }, set: loginItem.setEnabled))
            .disabled(approval != nil)
        if let approval {
            HStack {
                Text(approval.message).foregroundStyle(.secondary)
                Button(approval.buttonTitle, action: approval.openSettings)
            }
        }
        if loginItem.updateFailed {
            Text("无法更新开机自动启动。").foregroundStyle(.red)
        }
    }
}

private struct HostPermissionRows: View {
    let engine: HostSessionEngine

    var body: some View {
        let permissions = engine.permissions
        VStack(alignment: .leading, spacing: 12) {
            PermissionRow("屏幕录制", status: permissions.screenRecordingStatus) {
                HStack(spacing: 6) {
                    ForEach(engine.screenRecordingActions, id: \.self) { action in
                        if action == .authorize {
                            Button(action.label) { engine.requestPermission(.screenRecording) }
                                .accessibilityLabel("授权屏幕录制")
                        } else {
                            Button("重启主机") { AppRelaunch.restart() }
                                .help("若已在系统设置中授权，重启主机后生效")
                        }
                    }
                }
            }
            PermissionRow("辅助功能", status: permissions.accessibilityStatus) {
                HStack(spacing: 6) {
                    ForEach(engine.accessibilityActions, id: \.self) { action in
                        Button(action.label) {
                            if action == .authorize {
                                engine.requestPermission(.accessibility)
                            } else {
                                Task { await engine.resetAccessibility() }
                            }
                        }
                        .accessibilityLabel("\(action.label)辅助功能")
                    }
                }
                .disabled(engine.accessibilityResetInProgress)
            }
            PermissionRow("通知（可选）", status: engine.notificationPermissionStatus) {
                if let action = engine.notificationPermissionAction {
                    Button(action.label) {
                        Task { await engine.enableNotifications() }
                    }
                    .accessibilityLabel("设置通知权限")
                }
            }
            if let message = engine.accessibilityResetResult?.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let diagnostics = DiagnosticExporter(role: .host)
    private let loginItem = HostLoginItemSettings()
    private let autoLogin = HostAutoLogin()
    private let screenLockSetting = HostScreenLockSetting()
    private lazy var identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "hostName"))
    private lazy var serverAddress = ServerAddress.resolve()
    lazy var account = AccountSignIn(
        device: AccountDevice(role: .host, installationID: identity.id, name: identity.name),
        serverAddress: serverAddress, storage: KeychainDeviceCredentialStore(for: .host)
    )
    lazy var signaling = HostSignaling(account: account)
    lazy var engine = HostSessionEngine(
        makeCapture: { ScreenCaptureKitDisplay() }, permissionProbe: ScreenCaptureKitDisplay(),
        power: SystemHostPowerManagement(),
        notifications: SystemHostNotifications(),
        access: SystemHostPermissionAccess(),
        displayModes: SessionDisplayModes(control: CoreGraphicsDisplayModes()),
        screenLock: SystemHostScreenLock(),
        secondsSinceLocalInput: HostLocalInput.secondsSinceLastInput,
        diagnosticDebugLog: diagnostics.debugLog,
        cursorSource: SystemCursorSource(),
        clipboard: SystemClipboard.general,
        fileTransfers: FileTransferConfiguration(receivingFolder: LocalReceivingFolder.standard(for: .host),
                                                 confirmLargeFiles: FileTransferConfirmation.ask),
        revealDroppedFiles: { NSWorkspace.shared.activateFileViewerSelecting($0) },
        makePeer: WebRTCSessionFactory.monitoringHostEncoder().makePeer, send: signaling.send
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
            ],
            serverAddress: serverAddress, accessKey: signaling.accessKey
        )
    }

    func showSettings() {
        if settings == nil {
            settings = makeWindow(title: "主机设置", content: HostSettings(
                signaling: signaling, loginItem: loginItem, accessKey: signaling.accessKey,
                reconnect: { [weak self] in self?.connect() }
            ))
            settings?.delegate = self
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
        startRefreshingLoginItem()
    }

    private func startRefreshingLoginItem() {
        loginItem.refresh()
        autoLogin.refresh()
        Task { await screenLockSetting.refresh() }
        if loginItemStatusTask == nil {
            loginItemStatusTask = Task { [loginItem, autoLogin, screenLockSetting] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                    loginItem.refresh()
                    autoLogin.refresh()
                    // A slow read must not hold up the other checks.
                    Task { await screenLockSetting.refresh() }
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        let stillOpen = [settings, guide].contains { $0 !== closing && $0?.isVisible == true }
        guard !stillOpen else { return }
        loginItemStatusTask?.cancel()
        loginItemStatusTask = nil
    }

    func showSetup() {
        if guide == nil {
            let content = HostWindowLayout.permissionGuide(
                HostSetup(engine: engine, account: account, signaling: signaling, loginItem: loginItem,
                          autoLogin: autoLogin, screenLockSetting: screenLockSetting,
                          signOut: { [weak self] in self?.signOut() })
            )
            guide = makeWindow(title: "设置主机", content: content)
            guide?.delegate = self
        }
        NSApp.activate(ignoringOtherApps: true)
        guide?.makeKeyAndOrderFront(nil)
        startRefreshingLoginItem()
    }

    func signOut() {
        let alert = NSAlert()
        alert.messageText = "退出登录？"
        alert.informativeText = "会结束当前会话。" + HostSetup.signOutNote
        alert.addButton(withTitle: "退出登录")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            await signaling.signOut(engine: engine)
            showSetup()
        }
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
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signaling.onCredentialRejected = { [weak self] in self?.showSetup() }
        // Until controllers can sign in (DKS-264), a host on the access key keeps working without an account:
        // open the setup window for sign-in only when there is nothing else to register with.
        if account.credential == nil && signaling.accessKey.isEmpty {
            showSetup()
        } else {
            showGuideWhenPermissionStatusIsKnown()
        }
        loginItem.registerOnFirstLaunch()
        connect()
        diagnostics.startCheckpointing { [weak self] in
            guard let self else { return nil }
            return (engine.sessionDiagnosticsText, signaling.accessKey)
        }
    }

    func connect() {
        let address = serverAddress
        signaling.connect(engine: engine, name: identity.name, installationID: identity.id) {
            SignalingSocket(serverAddress: address, logSubsystem: "com.dkeepersun.macdesktop.host")
        }
    }

    private func showGuideWhenPermissionStatusIsKnown() {
        let permissions = engine.permissions
        if permissions.requiresGuidance {
            showSetup()
            return
        }
        guard permissions.screenRecording == .checking else { return }
        withObservationTracking {
            _ = engine.permissions
        } onChange: { [weak self] in
            Task { @MainActor in self?.showGuideWhenPermissionStatusIsKnown() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        diagnostics.startClosing()
        Task {
            await signaling.shutdown(engine: engine)
            await diagnostics.finishPendingWork(sessionStatistics: engine.sessionDiagnosticsText, accessKey: signaling.accessKey)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
