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
            Button("退出主机") {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate {
    private var engine: HostSessionEngine?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let configuration = UserDefaults.standard
        let identity = InstallationIdentity(name: configuration.string(forKey: "hostName"))
        let address = configuration.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
        guard let socket = SignalingSocket(serverAddress: address) else { return }

        let factory = WebRTCSessionFactory()
        let engine = HostSessionEngine(
            capture: ScreenCaptureKitDisplay(), cursorSource: SystemCursorSource(), makePeer: factory.makePeer, send: socket.send
        )
        self.engine = engine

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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine else { return .terminateNow }
        Task {
            await engine.close()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
