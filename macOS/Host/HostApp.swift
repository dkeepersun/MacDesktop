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
                    TimelineView(.animation(minimumInterval: 1, paused: startup.engine.menuIcon != .active)) { _ in
                        let status = startup.engine.menuStatus(goService: startup.signaling.connectionState)
                        VStack(alignment: .leading, spacing: 8) {
                            statusRow("Go 服务", status.goService)
                            statusRow("权限", status.permissions, defaultAction: .openPermissions)
                            statusRow("当前会话", status.session)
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
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        if startup.engine.canDisconnectSession {
                            let installationID = startup.engine.menuDisconnectControllerInstallationID
                            Button("断开会话") { startup.engine.disconnectFromMenu(installationID: installationID) }
                        }
                    }
                    Button("导出诊断信息…", action: startup.exportDiagnostics)
                    Button("设置…") { startup.showSettings() }
                    Button("关于主机") {
                        NSApp.activate(ignoringOtherApps: true)
                        NSApp.orderFrontStandardAboutPanel(nil)
                    }
                    Button("退出主机") { NSApp.terminate(nil) }
                }
            )
        } label: {
#if RELEASE_SMOKE
            startup.engine.menuIcon.label.onAppear {
                FileHandle.standardOutput.write(Data("主机菜单栏就绪\n".utf8))
            }
#else
            startup.engine.menuIcon.label
#endif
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
            case .openPermissions: ("打开权限设置", startup.showPermissions)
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
        let approval = loginItem.approvalPrompt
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
        .padding()
        .frame(width: 440)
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
    let signaling = HostSignaling()
    private let diagnostics = DiagnosticExporter(role: .host)
    private let loginItem = HostLoginItemSettings()
    private lazy var identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "hostName"))
    private lazy var serverAddress = ServerAddress.resolve()
    private var fileTransfers: FileTransferConfiguration? {
#if RELEASE_SMOKE
        nil
#else
        FileTransferConfiguration(receivingFolder: LocalReceivingFolder.standard(for: .host),
                                  confirmLargeFiles: FileTransferConfirmation.ask)
#endif
    }
    lazy var engine = HostSessionEngine(
        makeCapture: { ScreenCaptureKitDisplay() }, permissionProbe: ScreenCaptureKitDisplay(),
        power: SystemHostPowerManagement(),
        notifications: SystemHostNotifications(),
        access: SystemHostPermissionAccess(), diagnosticDebugLog: diagnostics.debugLog,
        cursorSource: SystemCursorSource(),
        clipboard: SystemClipboard.general,
        fileTransfers: fileTransfers,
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
        loginItem.refresh()
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
        if loginItemStatusTask == nil {
            loginItemStatusTask = Task { [loginItem] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                    loginItem.refresh()
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        loginItemStatusTask?.cancel()
        loginItemStatusTask = nil
    }

    func showPermissions() {
        if guide == nil {
            let content = HostWindowLayout.permissionGuide(
                VStack(alignment: .leading, spacing: 16) {
                    Text("授权后，局域网内的控制端可查看共享显示器并操作主机键鼠。")
                    HostPermissionRows(engine: engine)
                }
            )
            guide = makeWindow(title: "主机权限设置", content: content)
        }
        NSApp.activate(ignoringOtherApps: true)
        guide?.makeKeyAndOrderFront(nil)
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
#if !RELEASE_SMOKE
        showGuideWhenPermissionStatusIsKnown()
        loginItem.registerOnFirstLaunch()
        connect()
        diagnostics.startCheckpointing { [weak self] in
            guard let self else { return nil }
            return (engine.sessionDiagnosticsText, signaling.accessKey)
        }
#endif
    }

    func connect() {
        let address = serverAddress
        signaling.connect(engine: engine, name: identity.name, installationID: identity.id) {
            SignalingSocket(serverAddress: address)
        }
    }

    private func showGuideWhenPermissionStatusIsKnown() {
        let permissions = engine.permissions
        if permissions.requiresGuidance {
            showPermissions()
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
