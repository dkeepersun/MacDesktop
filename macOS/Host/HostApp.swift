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
            switch permissions.screenRecording {
            case .needsRestart:
                Text("屏幕录制：已授权，重启主机后生效")
                Button("重启主机") { restartHost() }
            case .checking:
                Text("屏幕录制：正在验证授权")
            case .missing:
                permissionRow("屏幕录制", granted: false, settings: .screenRecording)
                if engine.requestedScreenRecording {
                    Text("若已在系统设置中授权，重启主机后生效。")
                    Button("重启主机") { restartHost() }
                }
            case .available:
                permissionRow("屏幕录制", granted: true, settings: .screenRecording)
            }
            permissionRow("辅助功能", granted: permissions.accessibility, settings: .accessibility)
        }
    }

    private func restartHost() {
        do {
            try HostRelaunch.openAfterExit()
            NSApp.terminate(nil)
        } catch {
            NSApp.presentError(error)
        }
    }

    private func permissionRow(_ name: String, granted: Bool, settings: PrivacySettings) -> some View {
        VStack(alignment: .leading) {
            Text("\(name)：\(granted ? "已授权" : "未授权")")
            if !granted {
                Button("授权\(name)…") { engine.requestPermission(settings) }
            }
        }
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate {
    let signaling = HostSignaling()
    private lazy var identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "hostName"))
    private lazy var serverAddress = ServerAddress.resolve()
    lazy var engine = HostSessionEngine(
        makeCapture: { ScreenCaptureKitDisplay() }, permissionProbe: ScreenCaptureKitDisplay(),
        access: SystemHostPermissionAccess(), cursorSource: SystemCursorSource(),
        makePeer: WebRTCSessionFactory().makePeer, send: signaling.send
    )
    private var guide: NSWindow?
    private var settings: NSWindow?

    func showSettings() {
        if settings == nil {
            settings = makeWindow(title: "主机设置", content: HostSettings(
                signaling: signaling, accessKey: signaling.accessKey, reconnect: { [weak self] in self?.connect() }
            ))
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    private func showGuide() {
        let content = HostWindowLayout.permissionGuide(
            VStack(alignment: .leading, spacing: 16) {
                Text("授权后，局域网内的控制端可查看共享显示器并操作主机键鼠。")
                HostPermissionRows(engine: engine)
            }
        )
        let window = makeWindow(title: "主机权限设置", content: content)
        guide = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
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
            showGuide()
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
