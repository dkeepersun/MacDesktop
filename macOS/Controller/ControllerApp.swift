import ControllerCore
import OSLog
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @AppStorage("serverAddress") private var serverAddress = SignalingSocket.defaultAddress
    @Environment(\.openWindow) private var openWindow
    @State private var controller = ControllerModel()

    var body: some Scene {
        Window("控制端", id: "controller") {
            List(controller.hosts, id: \.installationID) { host in
                Button(host.name) {
                    Task {
                        if await controller.requestSession(with: host) {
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
            WebRTCVideoView(video: controller.video)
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

@MainActor @Observable
private final class ControllerModel {
    let video = WebRTCVideo()
    private(set) var hosts: [Device] = []
    private let identity = InstallationIdentity()
    private var address: String?
    private var connection: Task<Void, Never>?
    private var engine: ControllerSessionEngine?

    func connect(to address: String) {
        guard self.address != address else { return }
        self.address = address
        hosts = []

        let previous = connection
        previous?.cancel()
        connection = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.runConnection(to: address)
        }
    }

    func requestSession(with host: Device) async -> Bool {
        do {
            return try await engine?.requestSession(with: host) ?? false
        } catch {
            log(error)
            return false
        }
    }

    private func runConnection(to address: String) async {
        guard let socket = SignalingSocket(serverAddress: address) else { return }

        let factory = WebRTCSessionFactory(video: video)
        let engine = ControllerSessionEngine(makePeer: factory.makePeer, send: socket.send) { [weak self] hosts in
            self?.hosts = hosts
        }
        self.engine = engine
        defer {
            engine.close()
            self.engine = nil
        }

        do {
            try await socket.run(registering: {
                try await engine.register(name: identity.name, installationID: identity.id)
            }, receiving: engine.receive)
        } catch {
            if !Task.isCancelled { log(error) }
        }
    }

    private func log(_ error: Error) {
        Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "Signaling")
            .error("控制端信令失败：\(error.localizedDescription)")
    }
}
