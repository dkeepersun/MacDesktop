import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @NSApplicationDelegateAdaptor(ControllerLifecycle.self) private var lifecycle
    @AppStorage("serverAddress") private var serverAddress = SignalingSocket.defaultAddress
    @Environment(\.openWindow) private var openWindow
    @State private var controller: ControllerSessionEngine
    private let video: WebRTCVideo

    init() {
        let video = WebRTCVideo()
        self.video = video
        let identity = InstallationIdentity()
        _controller = State(initialValue: ControllerSessionEngine(
            name: UserDefaults.standard.string(forKey: "controllerName") ?? identity.name,
            installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer
        ))
    }

    var body: some Scene {
        Window("控制端", id: "controller") {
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
            .safeAreaInset(edge: .bottom, alignment: .leading) {
                if case .disconnected = controller.state {
                    Text(controller.state.description).padding(.horizontal)
                }
            }
            .frame(minWidth: 360, minHeight: 240)
            .onChange(of: serverAddress, initial: true) {
                lifecycle.controller = controller
                controller.connect(to: serverAddress)
            }
        }

        Window("会话", id: "session") {
            VStack {
                HStack {
                    Text(controller.state.description)
                    Spacer()
                    Button("断开会话") { Task { await controller.disconnect() } }
                        .disabled(!controller.state.canDisconnect)
                }
                .padding(.horizontal)
                WebRTCVideoView(video: video)
            }
            .frame(minWidth: 320, minHeight: 180)
            .onDisappear { Task { await controller.disconnect() } }
        }
        .defaultSize(width: 960, height: 540)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            ControllerSettings(serverAddress: serverAddress, name: controller.name) { address, name in
                controller.name = name
                UserDefaults.standard.set(name, forKey: "controllerName")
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
            TextField("控制端名称", text: $name)
            TextField("Go 服务地址", text: $serverAddress, prompt: Text("http://mac-mini.local:8080"))
            Button("保存") { save(serverAddress, name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
        .frame(width: 440)
    }
}

@MainActor private final class ControllerLifecycle: NSObject, NSApplicationDelegate {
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
