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
                    Text(startup.engine.state.label)
                    if let name = startup.engine.controllerName {
                        Text("控制端：\(name)")
                    }
                    Button("断开会话") { Task { await startup.engine.disconnect() } }
                        .disabled(!startup.engine.state.active)
                    Divider()
                    HostPermissionRows(engine: startup.engine)
                    Divider()
                    Button("退出主机") { NSApp.terminate(nil) }
                }
            )
        }
        .menuBarExtraStyle(.window)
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
    private let signaling = HostSignaling()
    lazy var engine = HostSessionEngine(
        makeCapture: { ScreenCaptureKitDisplay() }, permissionProbe: ScreenCaptureKitDisplay(),
        access: SystemHostPermissionAccess(), cursorSource: SystemCursorSource(),
        makePeer: WebRTCSessionFactory().makePeer, send: signaling.send
    )
    private var guide: NSWindow?

    private func showGuide() {
        let content = HostWindowLayout.permissionGuide(
            VStack(alignment: .leading, spacing: 16) {
                Text("授权后，局域网内的控制端可查看共享显示器并操作主机键鼠。")
                HostPermissionRows(engine: engine)
            }
        )
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = "主机权限设置"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        guide = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        showGuideWhenPermissionStatusIsKnown()
        let configuration = UserDefaults.standard
        let identity = InstallationIdentity(name: configuration.string(forKey: "hostName"))
        let address = configuration.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
        Task {
            await signaling.run(engine: engine, registration: HostSignaling.registration(
                name: identity.name, installationID: identity.id
            ), makeConnection: { SignalingSocket(serverAddress: address) })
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
