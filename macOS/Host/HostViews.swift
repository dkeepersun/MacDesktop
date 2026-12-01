import AppKit
import HostCore
import RemoteCore
import SwiftUI

// The host's views, outside `HostApp` so the UI snapshots render them off screen (DKS-516).

/// What the menu bar panel shows about the session. The app shows its engine's; the UI snapshots stand in for one.
@MainActor protocol HostMenuSession {
    var menuIcon: HostMenuIcon { get }
    var canDisconnectSession: Bool { get }
    var menuDisconnectControllerInstallationID: String? { get }
    func menuStatus(goService: HostGoServiceConnectionState, now: ContinuousClock.Instant) -> HostMenuStatus
}

extension HostSessionEngine: HostMenuSession {}

/// What the menu bar panel's rows and buttons do. `HostStartup` performs them.
struct HostMenuActions {
    var retryGoService: () -> Void
    var showSetup: () -> Void
    var showSessionRecovery: (_ reason: String, _ guidance: String, _ disconnectInstallationID: String?) -> Void
    var disconnect: (_ installationID: String?) -> Void
    var signOut: () -> Void
    var exportDiagnostics: () -> Void
    var showSettings: () -> Void
}

/// The menu bar panel.
struct HostMenuContent: View {
    let engine: HostSessionEngine
    let session: any HostMenuSession
    let onboarding: HostOnboarding
    let account: AccountSignIn
    let updates: HostUpdates
    let goService: HostGoServiceConnectionState
    let actions: HostMenuActions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The session row counts whole minutes (DKS-276).
            TimelineView(.animation(minimumInterval: 60, paused: session.menuIcon != .active)) { _ in
                let status = session.menuStatus(goService: goService, now: .now)
                VStack(alignment: .leading, spacing: 8) {
                    statusRow("Go 服务", status.goService)
                    statusRow("权限", status.permissions, defaultAction: .openPermissions)
                    statusRow("当前会话", status.session)
                    if let notice = status.displayAdjustment {
                        Text(verbatim: notice).foregroundStyle(.secondary)
                    }
                }
            }
            HostUpdateRows(updates: updates)
            Divider()
            FileTransferRows(presentation: engine.transferPresentation, cancel: engine.cancelFileTransfer)
                .frame(maxWidth: 360, alignment: .leading)
            if let notice = engine.transferPresentation.notice {
                Text(verbatim: notice).foregroundStyle(.secondary)
            }
            // Permissions come after signing in (DKS-510).
            if onboarding.step == .setUp {
                HostPermissionRows(engine: engine)
            }
            Divider()
            // While signed out, the Go service row reads 「未登录 · 登录…」 and opens the sign-in window.
            if let signedIn = account.credential {
                Text(verbatim: "账号：\(signedIn.email)").foregroundStyle(.secondary)
                Button("退出登录", action: actions.signOut)
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if session.canDisconnectSession {
                    let installationID = session.menuDisconnectControllerInstallationID
                    Button("断开会话") { actions.disconnect(installationID) }
                }
            }
            openHostWindowButton
            Button("导出诊断信息…", action: actions.exportDiagnostics)
            Button("设置…", action: actions.showSettings)
            Button("关于 MacDesktop Host") { AppAboutPanel.show() }
            Button("退出 MacDesktop Host") { NSApp.terminate(nil) }
        }
    }

    /// Always there (DKS-521); the red dot marks something to handle in the window.
    private var openHostWindowButton: some View {
        let needsAttention = onboarding.needsAttention || updates.needsAttention
        return Button(action: actions.showSetup) {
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
            case .retryGoService: ("重新连接 Go 服务", actions.retryGoService)
            case .openPermissions: ("打开权限设置", actions.showSetup)
            case .openSignIn: ("登录账号", actions.showSetup)
            case .showSessionRecovery(let guidance, let disconnectInstallationID):
                ("查看会话恢复方法", { actions.showSessionRecovery(row.detail, guidance, disconnectInstallationID) })
            }
            Button(action: perform) { label }
                .buttonStyle(.plain)
                .accessibilityHint(hint)
        } else {
            label
        }
    }
}

extension HostMenuIcon {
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

struct HostSettings: View {
    let loginItem: HostLoginItemSettings
    let account: AccountSignIn
    let signaling: HostSignaling
    let engine: HostSessionEngine

    var body: some View {
        Form {
            HostLoginItemRows(loginItem: loginItem)
            Section("控制端") {
                Toggle("向控制端显示屏幕缩略图",
                       isOn: Binding(get: { engine.showsThumbnails }, set: engine.setShowsThumbnails))
                Text("没有会话时，主机每分钟截一张主显示器的小图，经 Go 服务发给同一账号的控制端，显示在主机卡片上。锁屏时不截。Go 服务只把它放在内存里。关掉后卡片立即变回占位图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("也给分享码使用者看缩略图",
                       isOn: Binding(get: { engine.showsThumbnailsToShareCodeUsers },
                                     set: engine.setShowsThumbnailsToShareCodeUsers))
                    .disabled(!engine.showsThumbnails)
                Text("打开后，用分享码添加了这台主机的其他账号，在没有会话时也能看到这张小图。关掉后他们的卡片立即变回占位图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("分享码") {
                HostShareCodeRows(account: account, signaling: signaling)
            }
        }
        .padding()
        .frame(width: 440)
    }
}

/// The host's share code (DKS-488), in the settings and the setup window: the user of another account signs in on the
/// controller and controls this Mac with it. It does not expire; replacing it disconnects whoever uses the old one.
struct HostShareCodeRows: View {
    let account: AccountSignIn
    let signaling: HostSignaling
    @State private var confirmsReplacement = false

    /// Someone of another account signs in on the controller before entering the code (ADR 0006, DKS-541).
    static let explanation = "把分享码发给另一个账号的使用者。对方在控制端登录自己的账号后输入分享码，就能连接并控制这台 Mac，"
        + "看不到你账号里的其他设备。分享码不会过期；换一个之后，旧的立即失效。"

    var body: some View {
        let status = signaling.shareCode
        let connected = signaling.connectionState == .connected
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.explanation)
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
                Text("未能生成分享码，请稍后再试。")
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
struct HostSetup: View {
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
    /// The Go service address the user typed; empty means the built-in one.
    @State var serverAddress = ServerAddress.override()
    /// The address field shows only after 「修改 Go 服务地址…」(DKS-542); the form shows a typed address until then.
    @State var editsServerAddress = false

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
        // Signing out later starts with the address collapsed again.
        .onChange(of: onboarding.step) { if onboarding.step == .setUp { editsServerAddress = false } }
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
        AccountSignInForm(account, serverAddress: .field($serverAddress, isOpen: editsServerAddress) {
            editsServerAddress = true
        })
        .onChange(of: serverAddress) { changeServerAddress(serverAddress) }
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
            Button(AccountSignInForm.editServerAddressTitle) {
                // Back at the sign-in step, the address field is open.
                editsServerAddress = true
                signInAgain()
            }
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
struct HostLoginItemRows: View {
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

struct HostPermissionRows: View {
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
