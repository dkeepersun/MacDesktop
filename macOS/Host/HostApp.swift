import AppKit
import HostCore
import RemoteCore
import SwiftUI

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(HostStartup.self) private var startup

    var body: some Scene {
        MenuBarExtra("主机", systemImage: "display") {
            Text(startup.engine?.state.title ?? "无会话")
            if let name = startup.engine?.controllerName { Text("控制端 · " + name) }
            Button("断开会话") { Task { await startup.engine?.disconnect() } }
                .disabled(startup.engine?.state.active != true)
            Divider()
            Button("退出主机") { NSApplication.shared.terminate(nil) }
        }
    }
}

@MainActor
private final class HostStartup: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var engine: HostSessionEngine?
    private var signaling: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let configuration = UserDefaults.standard
        let identity = InstallationIdentity(name: configuration.string(forKey: "hostName"))
        let address = configuration.string(forKey: "serverAddress") ?? SignalingSocket.defaultAddress
        let factory = WebRTCSessionFactory()
        signaling = Task {
            await HostSignaling.run(name: identity.name, installationID: identity.id,
                                    makeConnection: { SignalingSocket(serverAddress: address) }) { connection in
                let next = HostSessionEngine(capture: ScreenCaptureKitDisplay(),
                                             makePeer: factory.makePeer, initialState: engine?.state ?? .idle,
                                             send: connection.send)
                engine = next
                return next
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let signaling else { return .terminateNow }
        signaling.cancel()
        Task { await signaling.value; sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}
