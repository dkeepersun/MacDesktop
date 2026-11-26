import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @AppStorage("serverAddress") private var serverAddress = SignalingSocket.defaultAddress
    @Environment(\.openWindow) private var openWindow
    @State private var controller: ControllerSessionEngine
    private let cursorDisplay: SessionCursorDisplay
    private let video: WebRTCVideo

    init() {
        let video = WebRTCVideo()
        self.video = video
        let cursorDisplay = SessionCursorDisplay()
        self.cursorDisplay = cursorDisplay
        let identity = InstallationIdentity()
        _controller = State(initialValue: ControllerSessionEngine(
            name: identity.name, installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer,
            cursorDisplay: cursorDisplay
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
            .frame(minWidth: 360, minHeight: 240)
            .onChange(of: serverAddress, initial: true) {
                controller.connect(to: serverAddress)
            }
        }

        Window("会话", id: "session") {
            WebRTCVideoView(video: video, cursor: cursorDisplay.cursor, pointerInside: controller.setPointerInsideVideo)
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
