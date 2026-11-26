import HostCore
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra("主机", systemImage: "display") {
            Text(startup.engine.state.label)
            if let name = startup.engine.controllerName {
                Text("控制端：\(name)")
            }
            Button("断开会话") { Task { await startup.engine.disconnect() } }
                .disabled(!startup.engine.state.active)
            Divider()
            Button("退出主机") { NSApplication.shared.terminate(nil) }
        }
    }
}

@MainActor private final class HostStartup: NSObject, NSApplicationDelegate {
    let signaling = HostSignaling()
    lazy var engine = HostSessionEngine(
        makeCapture: { ScreenCaptureKitDisplay() }, cursorSource: SystemCursorSource(),
        makePeer: WebRTCSessionFactory().makePeer, send: signaling.send
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        let configuration = UserDefaults.standard
        let identity = InstallationIdentity(name: configuration.string(forKey: "hostName"))
        let address = configuration.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
        Task {
            await signaling.run(engine: engine, registration: HostSignaling.registration(
                name: identity.name, installationID: identity.id
            ), makeConnection: { SignalingSocket(serverAddress: address) })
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
