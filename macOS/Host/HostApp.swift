import AppKit
import HostCore
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra("主机", systemImage: "display") {
            if let engine = startup.engine {
                Text(engine.state.description)
                if let name = engine.controllerName { Text("控制端 · \(name)") }
                if engine.state.canDisconnect {
                    Button("断开会话") { Task { await engine.disconnect() } }
                }
            }
            Button("退出主机") {
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var engine: HostSessionEngine?

    private var signalingTask: Task<Void, Never>?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let signalingTask else { return .terminateNow }
        signalingTask.cancel()
        Task {
            await signalingTask.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let configuration = UserDefaults.standard
        let identity = InstallationIdentity(name: configuration.string(forKey: "hostName"))
        let address = configuration.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
        let signaling = HostSignaling { SignalingSocket(serverAddress: address) }
        let engine = HostSessionEngine(
            capture: ScreenCaptureKitDisplay(), makePeer: WebRTCSessionFactory().makePeer, send: signaling.send
        )
        self.engine = engine
        signalingTask = Task { await signaling.run(engine: engine, name: identity.name, installationID: identity.id) }
    }
}
