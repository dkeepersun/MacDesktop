import AppKit
import HostCore
import Observation
import OSLog
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra("主机", systemImage: "display") {
            VStack(alignment: .leading, spacing: 12) {
                HostPermissionRows(engine: startup.engine)
                Divider()
                Button("退出主机") { NSApp.terminate(nil) }
            }
            .padding()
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
    private lazy var socket = SignalingSocket(
        serverAddress: UserDefaults.standard.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
    )
    lazy var engine = HostSessionEngine(
        capture: ScreenCaptureKitDisplay(), access: SystemHostPermissionAccess(),
        makePeer: WebRTCSessionFactory().makePeer, send: { [socket] message in
            guard let socket else { throw URLError(.badURL) }
            try await socket.send(message)
        }
    )
    private var guide: NSWindow?
    private var signaling: Task<Void, Never>?

    private func showGuide() {
        let content = VStack(alignment: .leading, spacing: 16) {
            Text("授权后，局域网内的控制端可查看共享显示器并操作主机键鼠。")
            HostPermissionRows(engine: engine)
        }
        .padding(20)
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
        let engine = engine
        showGuideWhenPermissionStatusIsKnown()
        let identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "hostName"))
        guard let socket else { return }

        signaling = Task {
            do {
                try await engine.runSignaling(on: socket, name: identity.name, installationID: identity.id)
            } catch {
                if !Task.isCancelled {
                    Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "Signaling")
                        .error("主机信令已结束：\(error.localizedDescription)")
                }
            }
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
        let signaling = signaling
        signaling?.cancel()
        Task {
            await signaling?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
