import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @AppStorage("serverAddress") private var serverAddress = SignalingSocket.defaultAddress
    @AppStorage("controllerName") private var controllerName = InstallationIdentity().name
    @NSApplicationDelegateAdaptor(ControllerStartup.self) private var startup
    @Environment(\.openWindow) private var openWindow
    @State private var controller: ControllerSessionEngine
    private let video: WebRTCVideo

    init() {
        let video = WebRTCVideo()
        self.video = video
        let identity = InstallationIdentity()
        _controller = State(initialValue: ControllerSessionEngine(
            name: identity.name, installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer
        ))
    }

    var body: some Scene {
        Window("控制端", id: "controller") {
            VStack {
                List(controller.hosts, id: \.installationID) { host in
                    Button(host.name) {
                        Task {
                            if (try? await controller.requestSession(with: host)) == true {
                                openWindow(id: "session")
                            }
                        }
                    }
                }
                .overlay {
                    if controller.hosts.isEmpty {
                        ContentUnavailableView("暂无在线主机", systemImage: "display")
                    }
                }
                if case .disconnected = controller.state { Text(controller.state.title) }
            }
            .frame(minWidth: 360, minHeight: 240)
            .onChange(of: serverAddress, initial: true) {
                controller.name = controllerName
                startup.controller = controller
                controller.connect(to: serverAddress)
            }
        }

        Window("会话", id: "session") {
            VStack {
                WebRTCVideoView(video: video)
                HStack {
                    Text(controller.state.title)
                    Spacer()
                    Button("断开会话") { Task { await controller.disconnect() } }
                        .disabled(!controller.state.active)
                }
                .padding(8)
            }
            .onDisappear { Task { await controller.disconnect() } }
            .frame(minWidth: 320, minHeight: 180)
        }
        .defaultSize(width: 960, height: 540)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            ControllerSettings(serverAddress: serverAddress, name: controllerName) { address, name in
                controllerName = name
                controller.name = name
                serverAddress = address
                controller.connect(to: address)
            }
        }
    }
}

private struct ControllerSettings: View {
    @State var serverAddress: String
    @State var name: String
    let save: (String, String) -> Void

    var body: some View {
        Form {
            TextField("Go 服务地址", text: $serverAddress, prompt: Text("http://mac-mini.local:8080"))
            TextField("控制端名称", text: $name)
            Button("保存") { save(serverAddress, name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .disabled(serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
        .frame(width: 440)
    }
}

@MainActor private final class ControllerStartup: NSObject, NSApplicationDelegate {
    weak var controller: ControllerSessionEngine?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        Task {
            await controller.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
