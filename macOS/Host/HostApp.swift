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
                    HostUpdateRows(updates: startup.updates)
                    Divider()
                    FileTransferRows(presentation: startup.engine.transferPresentation,
                                     cancel: startup.engine.cancelFileTransfer)
                        .frame(maxWidth: 360, alignment: .leading)
                    if let notice = startup.engine.transferPresentation.notice {
                        Text(verbatim: notice).foregroundStyle(.secondary)
                    }
                    // Permissions come after signing in (DKS-510).
                    if startup.onboarding.step == .setUp {
                        HostPermissionRows(engine: startup.engine)
                    }
                    Divider()
                    // While signed out, the Go service row reads 「未登录 · 登录…」 and opens the sign-in window.
                    if let signedIn = startup.account.credential {
                        Text(verbatim: "账号：\(signedIn.email)").foregroundStyle(.secondary)
                        Button("退出登录", action: startup.signOut)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        if startup.engine.canDisconnectSession {
                            let installationID = startup.engine.menuDisconnectControllerInstallationID
                            Button("断开会话") { startup.engine.disconnectFromMenu(installationID: installationID) }
                        }
                    }
                    openHostWindowButton
                    Button("导出诊断信息…", action: startup.exportDiagnostics)
                    Button("设置…") { startup.showSettings() }
                    Button("关于 MacDesktop Host") { AppAboutPanel.show() }
                    Button("退出 MacDesktop Host") { NSApp.terminate(nil) }
                }
            )
        } label: {
            startup.engine.menuIcon.label
        }
        .menuBarExtraStyle(.window)
    }

    /// Always there (DKS-521); the red dot marks something to handle in the window.
    private var openHostWindowButton: some View {
        let needsAttention = startup.onboarding.needsAttention || startup.updates.needsAttention
        return Button(action: startup.showSetup) {
            HStack(spacing: 6) {
                Text("打开主机窗口…")
                if needsAttention {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityValue(needsAttention ? "有需要处理的事" : "")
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
            case .retryGoService: ("重新连接 Go 服务", startup.onboarding.retry)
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
        let description = switch self {
        case .idle: "主机，空闲"
        case .connecting: "主机，正在连接会话"
        case .active: "主机，会话进行中"
        case .error: "主机，会话出错"
        }
        return menuBarImage.accessibilityLabel(description)
    }

    private var menuBarImage: Image {
        // The template comes from macOS/Icons/HostMenuBar.svg via scripts/generate_app_icons.py (DKS-522).
        guard let glyph = NSImage(named: "MenuBarIcon") else { return Image(systemName: "display") }
        guard let badge = HostMenuBadge(self) else { return Image(nsImage: glyph).renderingMode(.template) }
        return Image(nsImage: badge.image(over: glyph)).renderingMode(.original)
    }
}

/// A coloured mark at the lower right of the menu bar monitor for every state except idle.
/// Shape tells the states apart as well as colour: a ring while connecting, a dot during a session,
/// and a dot with an exclamation mark on error.
private enum HostMenuBadge {
    case connecting, active, error

    init?(_ icon: HostMenuIcon) {
        switch icon {
        case .idle: return nil
        case .connecting: self = .connecting
        case .active: self = .active
        case .error: self = .error
        }
    }

    /// Geometry in the 18 pt template, measured from the top left.
    private static let center = CGPoint(x: 14, y: 13.5)
    private static let radius = 3.75
    private static let gap = 1.25

    /// Draws lazily so the monitor follows the menu bar's light or dark appearance like a template would.
    func image(over glyph: NSImage) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            context.setBlendMode(.sourceAtop)
            context.setFillColor(NSColor.labelColor.cgColor)
            context.fill(rect)
            context.setBlendMode(.destinationOut)
            context.setFillColor(.black) // destination-out keeps 1 - alpha, so the cut needs an opaque fill
            context.fillEllipse(in: Self.circle(Self.radius + Self.gap))
            context.endTransparencyLayer()
            context.setBlendMode(.normal)
            draw(in: context)
            return true
        }
        image.isTemplate = false
        return image
    }

    private func draw(in context: CGContext) {
        let disc = Self.circle(Self.radius)
        switch self {
        case .connecting:
            context.setStrokeColor(NSColor.systemYellow.cgColor)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: disc.insetBy(dx: 0.75, dy: 0.75))
        case .active:
            context.setFillColor(NSColor.systemRed.cgColor)
            context.fillEllipse(in: disc)
        case .error:
            context.setFillColor(NSColor.systemOrange.cgColor)
            context.fillEllipse(in: disc)
            context.setFillColor(NSColor.white.cgColor)
            let x = Self.center.x
            context.fill(CGRect(x: x - 0.6, y: Self.center.y - 2.3, width: 1.2, height: 2.6))
            context.fillEllipse(in: CGRect(x: x - 0.65, y: Self.center.y + 0.95, width: 1.3, height: 1.3))
        }
    }

    private static func circle(_ radius: Double) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }
}

private struct HostSettings: View {
    let loginItem: HostLoginItemSettings
    let account: AccountSignIn
    let signaling: HostSignaling

    var body: some View {
        Form {
            HostLoginItemRows(loginItem: loginItem)
            Section("分享码") {
                HostShareCodeRows(account: account, signaling: signaling)
            }
        }
        .padding()
        .frame(width: 440)
    }
}

/// The host's share code (DKS-488), in the settings and the setup window: someone without an account controls this
/// Mac with it. It does not expire; replacing it disconnects whoever uses the old one.
private struct HostShareCodeRows: View {
    let account: AccountSignIn
    let signaling: HostSignaling
    @State private var confirmsReplacement = false

    var body: some View {
        let status = signaling.shareCode
        let connected = signaling.connectionState == .connected
        VStack(alignment: .leading, spacing: 8) {
            Text("把分享码发给别人，对方不用登录账号，就能在控制端连接并控制这台 Mac。分享码不会过期；换一个之后，旧的立即失效。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if account.credential == nil {
                Text("登录账号后才能生成分享码。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if connected, !status.available {
                Text("这个 Go 服务不支持分享码，请升级 Go 服务。")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let code = status.code {
                HStack {
                    Text(verbatim: code)
                        .font(.title2.monospaced())
                        .textSelection(.enabled)
                        .accessibilityLabel("分享码 \(code)")
                    Spacer()
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                    }
                    Button("换一个") { confirmsReplacement = true }
                        .disabled(!connected || !status.available || status.isCreating)
                }
            } else {
                Button("生成分享码", action: signaling.createShareCode)
                    .disabled(!connected || !status.available || status.isCreating)
            }
            if account.credential != nil, !connected {
                Text("主机连上 Go 服务后才能生成或更换分享码。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if status.isCreating {
                ProgressView().controlSize(.small)
            }
            if status.failed {
                Text("没能生成分享码，请稍后再试。")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .alert("换一个分享码？", isPresented: $confirmsReplacement) {
            Button("换一个", role: .destructive, action: signaling.createShareCode)
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧的分享码会立即失效，正在用它连接的控制端会马上断开。")
        }
    }
}

/// The setup window: signing in comes first (DKS-510). Once the Go service accepts the host, it shows the rest:
/// permissions, launch at login, automatic login and screen lock.
private struct HostSetup: View {
    let onboarding: HostOnboarding
    let engine: HostSessionEngine
    let account: AccountSignIn
    let signaling: HostSignaling
    let loginItem: HostLoginItemSettings
    let autoLogin: HostAutoLogin
    let screenLockSetting: HostScreenLockSetting
    let legacyApp: HostLegacyApp
    let changeServerAddress: (String) -> Void
    let signInAgain: () -> Void
    let signOut: () -> Void
    @State private var serverAddress = ServerAddress.override()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if legacyApp.isPresent {
                section("删除旧版主机", done: false) {
                    Text(legacyApp.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(legacyApp.buttonTitle, action: legacyApp.perform)
                    if let failure = legacyApp.failure {
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            section("1. 登录", done: onboarding.step == .setUp) {
                switch onboarding.step {
                case .signIn: signInStep
                case .connecting: connectingStep
                case .setUp: signedInStep
                }
            }
            if onboarding.step == .setUp {
                setUpSteps
            }
        }
    }

    @ViewBuilder private var signInStep: some View {
        Text("用管理员给你开通的账号登录。主机连上 Go 服务后，再设置权限和开机自动启动。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if signaling.signInNotice == .offline {
            Text("主机现在离线，重新登录后自动上线。")
                .font(.caption)
                .foregroundStyle(.red)
        }
        LabeledContent("Go 服务地址") {
            TextField("Go 服务地址", text: $serverAddress, prompt: Text(verbatim: ServerAddress.builtIn))
                .textFieldStyle(.roundedBorder)
                .disabled(account.isWorking)
                .onChange(of: serverAddress) { changeServerAddress(serverAddress) }
        }
        AccountSignInForm(account)
            .frame(minHeight: 220)
    }

    @ViewBuilder private var connectingStep: some View {
        if let problem = onboarding.connectionProblem {
            Text(problem)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在连接 Go 服务…").foregroundStyle(.secondary)
            }
        }
        HStack {
            Button("重试", action: onboarding.retry)
            Button("修改 Go 服务地址", action: signInAgain)
        }
    }

    @ViewBuilder private var signedInStep: some View {
        if let signedIn = account.credential {
            HStack {
                Text(verbatim: "已登录 \(signedIn.email)")
                Spacer()
                Button("退出登录", action: signOut)
            }
        }
        Text(Self.signOutNote)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var setUpSteps: some View {
        section("2. 权限", done: !engine.permissions.requiresGuidance) {
            HostPermissionRows(engine: engine)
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
        section("分享给别人（可选）", done: signaling.shareCode.code != nil) {
            HostShareCodeRows(account: account, signaling: signaling)
        }
        if !engine.permissions.requiresGuidance, loginItem.isEnabled, signaling.connectionState == .connected {
            Label("主机已就绪，控制端登录同一账号即可连接。", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        }
    }

    static let signOutNote = "退出登录后主机会离线，重新登录后才会再上线。"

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
        if let failure = loginItem.updateFailure {
            HStack {
                Text(failure.message).foregroundStyle(.red)
                Button(failure.buttonTitle, action: failure.retry)
            }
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
                                  content: HostSettings(loginItem: loginItem, account: account, signaling: signaling))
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
