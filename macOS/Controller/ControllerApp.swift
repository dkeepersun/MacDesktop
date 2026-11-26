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
        let identity = InstallationIdentity()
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
            .safeAreaInset(edge: .top, alignment: .leading) {
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    let reason = controller.keyboardCaptureUnavailableReason
                    VStack(alignment: .leading, spacing: 6) {
                        Text("辅助功能：\(reason == nil ? "已授权" : "未授权")")
                        Text("控制端需要辅助功能权限来截获键盘，将系统快捷键也转发给主机。")
                        if let reason {
                            Text("\(reason)仍可开始会话。")
                        }
                        Link("打开辅助功能设置", destination: PrivacySettings.accessibility.url)
                    }
                    .padding()
                }
            }
            .frame(minWidth: 360, minHeight: 300)
            .onChange(of: serverAddress, initial: true) {
                controller.connect(to: serverAddress)
            }
        }

        Window("会话", id: "session") {
            Group {
                if let error = controller.hostPermissionError {
                    ContentUnavailableView("无法开始会话", systemImage: "lock", description: Text(error))
                } else {
                    WebRTCVideoView(video: video)
                        .safeAreaInset(edge: .bottom) {
                            TimelineView(.periodic(from: .now, by: 2)) { _ in
                                if let reason = controller.keyboardCaptureUnavailableReason {
                                    Text(reason).padding(6)
                                }
                            }
                        }
                }
            }
            .frame(minWidth: 320, minHeight: 180)
        }
        .defaultSize(width: 960, height: 540)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            ControllerSettings(serverAddress: serverAddress) { address in
                serverAddress = address
                controller.connect(to: address)
            }
        }
    }
}

private struct ControllerSettings: View {
    @State var serverAddress: String
    let save: (String) -> Void

    var body: some View {
        Form {
            TextField("Go 服务地址", text: $serverAddress, prompt: Text("http://mac-mini.local:8080"))
            Button("保存") { save(serverAddress) }
                .disabled(serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
        .frame(width: 440)
    }
}
