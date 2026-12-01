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

/// What the menu bar panel's rows do. `HostStartup` performs them. Signing out is in the host window (DKS-547); the
/// account row opens it (DKS-585).
struct HostMenuActions {
    var retryGoService: () -> Void
    var showSetup: () -> Void
    var showSessionRecovery: (_ reason: String, _ guidance: String, _ disconnectInstallationID: String?) -> Void
    var disconnect: (_ installationID: String?) -> Void
    var exportDiagnostics: () -> Void
    var showSettings: () -> Void
}

/// The menu bar panel, in three groups like a menu (DKS-547): the session, the host, and the app.
struct HostMenuContent: View {
    let engine: HostSessionEngine
    let session: any HostMenuSession
    let onboarding: HostOnboarding
    let account: AccountSignIn
    let updates: HostUpdates
    let goService: HostGoServiceConnectionState
    let actions: HostMenuActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The session row counts whole minutes (DKS-276).
            TimelineView(.animation(minimumInterval: 60, paused: session.menuIcon != .active)) { _ in
                let status = session.menuStatus(goService: goService, now: .now)
                VStack(alignment: .leading, spacing: 0) {
                    sessionGroup(status)
                    HostMenuSeparator()
                    hostGroup(status)
                }
            }
            HostMenuSeparator()
            HostUpdateRows(updates: updates)
            Button("导出诊断信息…", action: actions.exportDiagnostics)
            Button("关于 MacDesktop Host") { AppAboutPanel.show() }
            Button("退出 MacDesktop Host") { NSApp.terminate(nil) }
        }
        .buttonStyle(HostMenuRowStyle())
    }

    @ViewBuilder private func sessionGroup(_ status: HostMenuStatus) -> some View {
        statusRow("当前会话", status.session)
        if let notice = status.displayAdjustment {
            HostMenuNote(notice)
        }
        // The transfers keep their own bordered 「取消」 buttons.
        FileTransferRows(presentation: engine.transferPresentation, cancel: engine.cancelFileTransfer)
            .buttonStyle(.automatic)
            .hostMenuRowInsets()
        if let notice = engine.transferPresentation.notice {
            HostMenuNote(notice)
        }
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if session.canDisconnectSession {
                let installationID = session.menuDisconnectControllerInstallationID
                Button("断开会话") { actions.disconnect(installationID) }
            }
        }
    }

    @ViewBuilder private func hostGroup(_ status: HostMenuStatus) -> some View {
        statusRow("Go 服务", status.goService)
        statusRow("权限", status.permissions, defaultAction: .openPermissions)
        // Each permission only while one needs the user (DKS-547), under the 「权限」 title.
        if status.showsPermissionDetails {
            HostPermissionRows(engine: engine)
                .buttonStyle(.automatic)
                .padding(.leading, HostMenuMetrics.statusTitleIndent)
                .hostMenuRowInsets()
                .padding(.vertical, 4)
        }
        // While signed out, the Go service row reads 「未登录 · 登录…」 and opens the sign-in window.
        // The account opens the setup window, whose first step signs out (DKS-585): the window does not scroll, so
        // step 1 is at its top.
        if let signedIn = account.credential {
            Button(action: actions.showSetup) {
                HStack(spacing: 0) {
                    Text("账号：").fixedSize()
                    Text(verbatim: signedIn.email)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(Text(verbatim: "账号：\(signedIn.email)"))
            .accessibilityHint(Self.accountRowHint(onboarding.step))
        }
        openHostWindowButton
        Button("设置…", action: actions.showSettings)
    }

    /// Step 1 has 「退出登录…」 only once the Go service accepted the host; while connecting it has 「重试」.
    static func accountRowHint(_ step: HostOnboarding.Step) -> String {
        step == .setUp ? "打开「设置主机」窗口，在第 1 步退出登录" : "打开「设置主机」窗口"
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
        let label = HostMenuStatusLabel(title: title, problem: row.action != nil, showsChevron: action != nil) {
            // The controller's name on a line of its own, so nothing is cut short (DKS-547).
            if let subject = row.subject {
                Text(verbatim: subject)
            }
            Text(verbatim: row.status).foregroundStyle(.secondary)
        }

        if let action {
            let (hint, perform): (String, () -> Void) = switch action {
            case .retryGoService: ("重新连接 Go 服务", actions.retryGoService)
            case .openPermissions: ("打开权限设置", actions.showSetup)
            case .openSignIn: ("登录账号", actions.showSetup)
            case .openUpdate: ("打开主机窗口检查更新", actions.showSetup)
            case .showSessionRecovery(let guidance, let disconnectInstallationID):
                ("查看会话恢复方法", { actions.showSessionRecovery(row.detail, guidance, disconnectInstallationID) })
            }
            Button(action: perform) { label }
                .accessibilityHint(hint)
        } else {
            label.hostMenuRow()
        }
    }
}

/// A status row of the menu bar panel: a dot, the title, and the detail lines beside it. A row that does something
/// ends in a chevron.
struct HostMenuStatusLabel<Detail: View>: View {
    let title: String
    let problem: Bool
    var showsChevron = false
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: HostMenuMetrics.statusDotSpacing) {
            Circle()
                .fill(problem ? Color.red : Color.green)
                .frame(width: HostMenuMetrics.statusDot, height: HostMenuMetrics.statusDot)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                .accessibilityHidden(true)
            Text(title).fixedSize()
            VStack(alignment: .leading, spacing: 2) { detail }
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// A row of the menu bar panel; `highlighted` draws it as the menu item under the pointer.
    func hostMenuRow(highlighted: Bool = false) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, HostMenuMetrics.rowInset)
            .padding(.vertical, 4)
            .foregroundStyle(highlighted ? AnyShapeStyle(Color(nsColor: .selectedMenuItemTextColor))
                                         : AnyShapeStyle(.primary))
            .background(highlighted ? Color(nsColor: .selectedContentBackgroundColor) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
    }

    /// Content of the menu bar panel that is not a row of its own, lined up with the rows' text.
    func hostMenuRowInsets() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, HostMenuMetrics.rowInset)
    }
}

/// A button of the menu bar panel, drawn as a menu item: highlighted under the pointer and while pressed.
struct HostMenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        /// The panel closes without the pointer leaving the row: only the open panel, which is key, highlights.
        @Environment(\.controlActiveState) private var activeState
        @State private var hovering = false

        var body: some View {
            let pointed = hovering && activeState == .key
            configuration.label
                .hostMenuRow(highlighted: isEnabled && (pointed || configuration.isPressed))
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
        }
    }
}

/// Between the panel's groups, like a menu's separator.
struct HostMenuSeparator: View {
    var body: some View {
        Divider()
            .padding(.horizontal, HostMenuMetrics.rowInset)
            .padding(.vertical, 5)
    }
}

/// A secondary line of the menu bar panel that does nothing when clicked.
struct HostMenuNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .hostMenuRow()
    }
}

@MainActor extension HostMenuIcon {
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
        guard let image = HostMenuBarImage.image(for: self) else { return Image(systemName: "display") }
        return Image(nsImage: image).renderingMode(image.isTemplate ? .template : .original)
    }
}

struct HostSettings: View {
    let loginItem: HostLoginItemSettings
    let account: AccountSignIn
    let signaling: HostSignaling
    let engine: HostSessionEngine
    /// `HostStartup.signOut()`, which step 1 of the setup window also calls (DKS-585).
    let signOut: () -> Void
    /// Opens the setup window, to sign in.
    let showSetup: () -> Void

    /// A grouped form like the controller's settings (DKS-546): 「账号」 (DKS-585), 「启动」, 「缩略图」 (DKS-515),
    /// 「分享码」.
    var body: some View {
        Form {
            Section("账号") {
                accountRows
            }
            Section("启动") {
                HostLoginItemRows(loginItem: loginItem)
            }
            Section("缩略图") {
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
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 480)
    }

    /// The account and the Go service it belongs to, like the controller's 「账号」, with 「退出登录…」 beside it.
    @ViewBuilder private var accountRows: some View {
        if let signedIn = account.credential {
            LabeledContent("当前账号") {
                HStack {
                    Text(verbatim: signedIn.email)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button(HostSignOut.buttonTitle, action: signOut)
                }
            }
            LabeledContent("Go 服务地址") {
                Text(verbatim: signedIn.serverAddress)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Text(HostSignOut.note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            LabeledContent("当前账号") {
                HStack {
                    Text("未登录").foregroundStyle(.secondary)
                    Button("登录…", action: showSetup)
                }
            }
        }
    }
}

/// Signing out of the host (DKS-585), from step 1 of the setup window and from 「账号」 in the settings: both call
/// `HostStartup.signOut()`, which asks with this alert and then signs out through `HostSignaling.signOut(engine:)`.
enum HostSignOut {
    /// The ellipsis: an alert asks first.
    static let buttonTitle = "退出登录…"
    static let note = "退出登录后主机会离线，分享码也会失效。重新登录后主机才会再上线，分享码要重新生成。"

    /// 「取消」 is the default button, so Return does not sign out, and Esc cancels too; 「退出登录」 is red and has no
    /// key (DKS-548 H1).
    ///
    /// The keys are set here rather than left to `NSAlert`: it gives Esc instead of Return to a button titled like
    /// AppKit's localized 「Cancel」, which 「取消」 is in the Chinese app, and then no button is the default. The tests
    /// pass that title as `cancelTitle`, since AppKit runs in English in the test process.
    @MainActor static func makeAlert(cancelTitle: String = "取消") -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "退出登录？"
        alert.informativeText = "会结束当前会话。" + note
        let cancel = alert.addButton(withTitle: cancelTitle)
        cancel.keyEquivalent = "\r"
        let signOut = alert.addButton(withTitle: "退出登录")
        signOut.keyEquivalent = ""
        signOut.hasDestructiveAction = true
        // A button can have one key: Esc gets a button of no size that clicks 「取消」, added once the alert laid out
        // its own, so the alert keeps its size. VoiceOver must not find it: its cell is the accessibility element the
        // panel lists, so both are hidden.
        alert.layout()
        let escape = NSButton(frame: .zero)
        escape.isBordered = false
        escape.title = ""
        escape.keyEquivalent = "\u{1b}"
        escape.refusesFirstResponder = true
        escape.setAccessibilityElement(false)
        escape.cell?.setAccessibilityElement(false)
        escape.target = cancel
        escape.action = #selector(NSButton.performClick(_:))
        alert.window.contentView?.addSubview(escape)
        return alert
    }

    @MainActor static func confirm() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return makeAlert().runModal() == .alertSecondButtonReturn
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
/// permissions, launch at login, automatic login and screen lock. A line at the top says how far it is, finished steps
/// fold into one line, and the step to do now has the prominent button (DKS-547).
struct HostSetup: View {
    let onboarding: HostOnboarding
    let engine: HostSessionEngine
    let account: AccountSignIn
    let signaling: HostSignaling
    let loginItem: HostLoginItemSettings
    let autoLogin: HostAutoLogin
    let screenLockSetting: HostScreenLockSetting
    let legacyApp: HostLegacyApp
    /// 「检查更新…」 when the Go service refuses this version (DKS-543).
    let updates: HostUpdates
    let changeServerAddress: (String) -> Void
    let signInAgain: () -> Void
    let signOut: () -> Void
    /// The Go service address the user typed; empty means the built-in one.
    @State var serverAddress = ServerAddress.override()
    /// The address field shows only after 「修改 Go 服务地址…」(DKS-542); the form shows a typed address until then.
    @State var editsServerAddress = false

    var body: some View {
        let progress = setupProgress
        VStack(alignment: .leading, spacing: 18) {
            HostSetupProgressHeader(progress: progress)
            // Things to handle that are not steps (DKS-547).
            HostUpdateLocationNotice(updates: updates)
            if legacyApp.isPresent {
                legacyAppBanner
            }
            if onboarding.step == .setUp, let requirement = onboarding.updateRequirement {
                updateBanner(requirement)
            }
            step("1. 登录", done: progress.isDone(.signIn)) {
                if onboarding.step == .connecting { connectingStep } else { signInStep }
            } folded: {
                signedInSummary
            }
            if onboarding.step == .setUp {
                setUpSteps(progress)
            }
        }
        // Signing out later starts with the address collapsed again.
        .onChange(of: onboarding.step) { if onboarding.step == .setUp { editsServerAddress = false } }
    }

    private var setupProgress: HostSetupProgress {
        HostSetupProgress(
            signedIn: onboarding.step == .setUp, permissionsGranted: !engine.permissions.requiresGuidance,
            launchesAtLogin: loginItem.isEnabled, logsInAutomatically: autoLogin.isEnabled,
            screenLockOff: screenLockSetting.isOff, goServiceConnected: signaling.connectionState == .connected
        )
    }

    private var legacyAppBanner: some View {
        HostWindowBanner("还装着旧版主机") {
            Text(legacyApp.message)
            Button(legacyApp.buttonTitle, action: legacyApp.perform)
            if let failure = legacyApp.failure {
                Text(failure).foregroundStyle(.red)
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
        // The form's 「登录」 is the window's default button.
        AccountSignInForm(account, serverAddress: .field($serverAddress, isOpen: editsServerAddress) {
            editsServerAddress = true
        })
        .onChange(of: serverAddress) { changeServerAddress(serverAddress) }
    }

    @ViewBuilder private var connectingStep: some View {
        if let requirement = onboarding.updateRequirement {
            updateRequired(requirement) { editServerAddressButton }
        } else {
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
                    .buttonStyle(.borderedProminent)
                editServerAddressButton
            }
        }
    }

    /// Like the controller's sign-in window (DKS-543): what to do in the title, the update as the default button and
    /// 「重试」 next to it, for a Go service that lowers its minimum version again.
    @ViewBuilder private func updateRequired(_ requirement: String, @ViewBuilder leading: () -> some View) -> some View {
        Label("需要更新主机", systemImage: "exclamationmark.triangle.fill")
            .font(.headline)
            .foregroundStyle(.red)
        Text(requirement)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        updateButtons(leading: leading)
    }

    /// 「检查更新…」 is the default button, 「重试」 an ordinary one next to it.
    private func updateButtons(@ViewBuilder leading: () -> some View) -> some View {
        HStack {
            leading()
            Spacer()
            Button("重试", action: onboarding.retry)
            Button("检查更新…", action: updates.checkForUpdates)
                .keyboardShortcut(.defaultAction)
                .disabled(!updates.canCheckForUpdates)
                .help(updates.unavailableReason ?? "")
        }
    }

    /// A host set up before and refused later, for example after the Go service was upgraded: not a step, so a banner
    /// like the old Host.app's (DKS-547).
    private func updateBanner(_ requirement: String) -> some View {
        HostWindowBanner("需要更新主机") {
            Text(requirement)
            updateButtons { EmptyView() }
        }
    }

    private var editServerAddressButton: some View {
        Button(AccountSignInForm.editServerAddressTitle) {
            // Back at the sign-in step, the address field is open.
            editsServerAddress = true
            signInAgain()
        }
    }

    /// Step 1 folded: signing out is here, no longer in the menu (DKS-547), whose account row opens this window, and in
    /// the settings' 「账号」 (DKS-585).
    @ViewBuilder private var signedInSummary: some View {
        if let signedIn = account.credential {
            Text(verbatim: signedIn.email)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Button(HostSignOut.buttonTitle, action: signOut)
                .controlSize(.small)
        }
    }

    @ViewBuilder private func setUpSteps(_ progress: HostSetupProgress) -> some View {
        // Done with the required ones; open while notifications are off, like the menu's list.
        let permissionsNeedUser = engine.permissions.needUser(notification: engine.notificationPermissionStatus)
        step("2. 权限", done: progress.isDone(.permissions), folds: !permissionsNeedUser) {
            HostPermissionRows(engine: engine, highlightsNextAction: progress.current == .permissions)
        }
        // Open while switching it off failed: the retry is in there.
        step("3. 开机自动启动", done: progress.isDone(.launchAtLogin), folds: loginItem.updateFailure == nil) {
            HostLoginItemRows(loginItem: loginItem, prominent: progress.current == .launchAtLogin)
        }
        step("4. 开机自动登录", done: progress.isDone(.autoLogin)) {
            Text(autoLogin.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let title = autoLogin.settingsButtonTitle {
                Button(title, action: autoLogin.openSettings)
                    .prominent(progress.current == .autoLogin)
            }
        }
        step("5. 不自动锁屏", done: progress.isDone(.screenLock)) {
            Text(screenLockSetting.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let title = screenLockSetting.settingsButtonTitle {
                Button(title, action: screenLockSetting.openSettings)
                    .prominent(progress.current == .screenLock)
            }
        }
        // Optional, so not counted, and it stays open: the code is to be copied.
        section("分享给别人（可选）", done: signaling.shareCode.code != nil) {
            HostShareCodeRows(account: account, signaling: signaling)
        }
    }

    /// A numbered step: open while it is to do, one line once done. A done step with something left to show, such as
    /// a failure or an optional permission, stays open with `folds` false.
    @ViewBuilder private func step(
        _ title: String, done: Bool, folds: Bool = true, @ViewBuilder content: () -> some View,
        @ViewBuilder folded: () -> some View = { EmptyView() }
    ) -> some View {
        if done, folds {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(title).foregroundStyle(.secondary)
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityValue("已完成")
                Spacer(minLength: 8)
                folded()
            }
        } else {
            section(title, done: done, content: content)
        }
    }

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

/// The top of the setup window (DKS-547): how many steps are left, or that the host is ready.
struct HostSetupProgressHeader: View {
    let progress: HostSetupProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if progress.isReady {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
                Text(progress.headline).font(.title3.weight(.semibold))
            }
            // From the first step done: an empty bar before signing in says nothing.
            if !progress.isReady, progress.remaining > 0, !progress.done.isEmpty {
                let total = HostSetupProgress.Step.allCases.count
                ProgressView(value: Double(total - progress.remaining), total: Double(total))
                    .accessibilityHidden(true)
            }
            if let note = progress.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Something at the top of the host window to handle that is not a step (DKS-547): an old Host.app, or an app that
/// cannot update itself.
struct HostWindowBanner<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                content
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

extension View {
    /// The step to do now has the window's prominent button (DKS-547).
    @ViewBuilder func prominent(_ isProminent: Bool) -> some View {
        if isProminent {
            buttonStyle(.borderedProminent)
        } else {
            self
        }
    }
}

/// The launch-at-login switch, shared by the setup and settings windows. In the setup window, `prominent` marks its
/// buttons as the ones to click now.
struct HostLoginItemRows: View {
    let loginItem: HostLoginItemSettings
    var prominent = false

    var body: some View {
        let approval = loginItem.approvalPrompt
        // Not 「开机自动启动」 again under the step of that name (DKS-547).
        Toggle("登录 Mac 时自动打开主机", isOn: Binding(get: { loginItem.isEnabled }, set: loginItem.setEnabled))
            .disabled(approval != nil)
        if let approval {
            HStack {
                Text(approval.message).foregroundStyle(.secondary)
                Button(approval.buttonTitle, action: approval.openSettings)
                    .prominent(prominent)
            }
        }
        if let failure = loginItem.updateFailure {
            HStack {
                Text(failure.message).foregroundStyle(.red)
                Button(failure.buttonTitle, action: failure.retry)
                    .prominent(prominent)
            }
        }
    }
}

/// The permissions, in the setup window and in the menu while one needs the user. `highlightsNextAction` gives the
/// first missing one's button the prominent style, in the setup window while this is the step to do.
struct HostPermissionRows: View {
    let engine: HostSessionEngine
    var highlightsNextAction = false

    private enum Next { case screenRecording, accessibility }

    /// Screen recording first, then accessibility; notifications are optional.
    private var next: Next? {
        guard highlightsNextAction else { return nil }
        if !engine.screenRecordingActions.isEmpty { return .screenRecording }
        return engine.permissions.accessibility ? nil : .accessibility
    }

    var body: some View {
        let permissions = engine.permissions
        VStack(alignment: .leading, spacing: 12) {
            PermissionRow("屏幕录制", status: permissions.screenRecordingStatus) {
                HStack(spacing: 6) {
                    ForEach(engine.screenRecordingActions, id: \.self) { action in
                        let first = action == engine.screenRecordingActions.first
                        if action == .authorize {
                            Button(action.label) { engine.requestPermission(.screenRecording) }
                                .accessibilityLabel("授权屏幕录制")
                                .prominent(next == .screenRecording && first)
                        } else {
                            Button("重启主机") { AppRelaunch.restart() }
                                .help("若已在系统设置中授权，重启主机后生效")
                                .prominent(next == .screenRecording && first)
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
                        .prominent(next == .accessibility && action == engine.accessibilityActions.first)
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
