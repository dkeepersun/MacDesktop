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
            HostMenu(readPermissions: startup.readPermissions)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct HostMenu: View {
    let readPermissions: () -> HostPermissions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                let permissions = readPermissions()
                VStack(alignment: .leading, spacing: 12) {
                    permissionRow("屏幕录制", granted: permissions.screenRecording, settings: .screenRecording)
                    permissionRow("辅助功能", granted: permissions.accessibility, settings: .accessibility)
                }
            }
            Divider()
            Button("退出主机") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding()
    }

    private func permissionRow(_ name: String, granted: Bool, settings: PrivacySettings) -> some View {
        VStack(alignment: .leading) {
            Text("\(name)：\(granted ? "已授权" : "未授权")")
            if !granted {
                Link("打开\(name)设置", destination: settings.url)
            }
        }
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate {
    let readPermissions: () -> HostPermissions = HostPermissions.current

    func applicationDidFinishLaunching(_ notification: Notification) {
        let configuration = UserDefaults.standard
        let identity = InstallationIdentity(name: configuration.string(forKey: "hostName"))
        let address = configuration.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
        guard let socket = SignalingSocket(serverAddress: address) else { return }

        let factory = WebRTCSessionFactory()
        let engine = HostSessionEngine(
            capture: ScreenCaptureKitDisplay(), readPermissions: readPermissions,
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
