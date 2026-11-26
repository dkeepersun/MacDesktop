import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @AppStorage("serverAddress") private var serverAddress = SignalingSocket.defaultAddress
    @Environment(\.openWindow) private var openWindow
    @State private var controller: ControllerSessionEngine
    private let video: WebRTCVideo

    init() {
        let video = WebRTCVideo()
        self.video = video
        let identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "controllerName"))
        _controller = State(initialValue: ControllerSessionEngine(
            name: identity.name, installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer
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
            .safeAreaInset(edge: .bottom) {
                if case .disconnected = controller.state {
                    Text(controller.state.label).padding(8)
                }
            }
            .frame(minWidth: 360, minHeight: 240)
            .onChange(of: serverAddress, initial: true) {
                controller.connect(to: serverAddress)
            }
        }

        Window("会话", id: "session") {
            VStack {
                HStack {
                    Text(controller.state.label)
                    Spacer()
                    Button("断开会话") { Task { await controller.disconnect() } }
                        .disabled(!controller.state.active)
                }
                .padding(8)
                WebRTCVideoView(video: video)
            }
            .frame(minWidth: 320, minHeight: 180)
            .onDisappear { Task { await controller.disconnect() } }
        }
        .defaultSize(width: 960, height: 540)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            ControllerSettings(serverAddress: serverAddress, name: controller.name) { address, name in
                UserDefaults.standard.set(name, forKey: "controllerName")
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
            TextField("控制端名称", text: $name)
            TextField("Go 服务地址", text: $serverAddress, prompt: Text("http://mac-mini.local:8080"))
            Button("保存") { save(serverAddress, name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .disabled(serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
        .frame(width: 440)
    }
}
