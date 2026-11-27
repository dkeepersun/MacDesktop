import AppKit
import HostCore
import Observation
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra("主机", systemImage: "display") {
            HostWindowLayout.menuPanel(
                VStack(alignment: .leading, spacing: 12) {
                    Text(startup.signaling.accessKeyError ?? startup.engine.state.label)
                    if let name = startup.engine.controllerName {
                        Text("控制端：\(name)")
                    }
                    Button("断开会话") { Task { await startup.engine.disconnect() } }
                        .disabled(!startup.engine.state.active)
                    Divider()
                    PermissionRow("权限", status: startup.engine.permissions.summaryStatus) {
                        Button("权限设置…") { startup.showPermissions() }
                    }
                    HostPermissionRows(engine: startup.engine)
                    Divider()
                    Button("设置…") { startup.showSettings() }
                    Button("退出主机") { NSApp.terminate(nil) }
                }
            )
        }
        .menuBarExtraStyle(.window)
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
    private let loginItem = HostLoginItemSettings()
    private lazy var identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "hostName"))
    private lazy var serverAddress = ServerAddress.resolve()
    lazy var engine = HostSessionEngine(
        makeCapture: { ScreenCaptureKitDisplay() }, permissionProbe: ScreenCaptureKitDisplay(),
        power: SystemHostPowerManagement(),
        access: SystemHostPermissionAccess(), cursorSource: SystemCursorSource(),
        clipboard: SystemClipboard.general,
        makePeer: WebRTCSessionFactory.monitoringHostEncoder().makePeer, send: signaling.send
    )
    private var guide: NSWindow?
    private var settings: NSWindow?
    private var loginItemStatusTask: Task<Void, Never>?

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

    private func makeWindow(title: String, content: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        showGuideWhenPermissionStatusIsKnown()
        loginItem.registerOnFirstLaunch()
        connect()
    }

    private func connect() {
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
        Task {
            await signaling.shutdown(engine: engine)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
