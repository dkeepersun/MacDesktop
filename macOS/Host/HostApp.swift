import AppKit
import HostCore
import OSLog
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra("主机", systemImage: "display") {
            VStack(alignment: .leading, spacing: 12) {
                HostPermissionRows(access: startup.access)
                Divider()
                Button("退出主机") { NSApp.terminate(nil) }
            }
            .padding()
        }
        .menuBarExtraStyle(.window)
    }
}

private struct HostPermissionRows: View {
    let access: HostPermissionAccess

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let permissions = access.current
            VStack(alignment: .leading, spacing: 12) {
                if permissions.screenRecording == .needsRestart {
                    Text("屏幕录制：已授权，重启主机后生效")
                    Button("重启主机") { restartHost() }
                } else {
                    permissionRow("屏幕录制", granted: permissions.screenRecording == .available, settings: .screenRecording)
                }
                if permissions.screenRecording == .missing && access.requestedScreenRecording {
                    Text("若已在系统设置中授权，重启主机后生效。")
                    Button("重启主机") { restartHost() }
                }
                permissionRow("辅助功能", granted: permissions.accessibility, settings: .accessibility)
            }
            .task(id: permissions.screenRecording) { await access.checkNewScreenGrant() }
        }
    }

    private func restartHost() {
        // Wait for the old host to exit before registering the same installation ID again.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2""#,
            "relaunch-host", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        do {
            try relaunch.run()
            NSApp.terminate(nil)
        } catch {
            NSApp.presentError(error)
        }
    }

    private func permissionRow(_ name: String, granted: Bool, settings: PrivacySettings) -> some View {
        VStack(alignment: .leading) {
            Text("\(name)：\(granted ? "已授权" : "未授权")")
            if !granted {
                Button("授权\(name)…") { access.request(settings) }
            }
        }
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate {
    let access = HostPermissionAccess()
    private var guide: NSWindow?

    private func showGuide() {
        let content = VStack(alignment: .leading, spacing: 16) {
            Text("授权后，局域网内的控制端可查看共享显示器并操作主机键鼠。")
            HostPermissionRows(access: access)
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
        if access.current.requiresGuidance { showGuide() }
        let configuration = UserDefaults.standard
        let identity = InstallationIdentity(name: configuration.string(forKey: "hostName"))
        let address = configuration.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
        guard let socket = SignalingSocket(serverAddress: address) else { return }

        let factory = WebRTCSessionFactory()
        let engine = HostSessionEngine(
            capture: ScreenCaptureKitDisplay(), access: access,
            makePeer: factory.makePeer, send: socket.send
        )

        Task {
            do {
                try await socket.run(registering: {
                    try await engine.register(name: identity.name, installationID: identity.id)
                }, receiving: engine.receive)
            } catch {
                Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "Signaling")
                    .error("主机信令已结束：\(error.localizedDescription)")
            }
            await engine.close()
        }
    }
}
