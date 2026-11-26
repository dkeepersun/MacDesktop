import AppKit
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
                HStack {
                    Button(host.name) {
                        Task {
                            if (try? await controller.requestSession(with: host)) == true {
                                openWindow(id: "session")
                            }
                        }
                    }
                    .disabled(!host.online)
                    Spacer()
                    Text(host.online ? "在线" : "离线")
                        .foregroundStyle(.secondary)
                }
            }
            .overlay {
                if controller.hosts.isEmpty {
                    ContentUnavailableView("暂无主机", systemImage: "display")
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
            .safeAreaInset(edge: .bottom) {
                if case .disconnected = controller.state {
                    Text(controller.state.label).padding(8)
                }
            }
            .frame(minWidth: 360, minHeight: 300)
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
                if let error = controller.hostPermissionError {
                    ContentUnavailableView("无法开始会话", systemImage: "lock", description: Text(error))
                } else {
                    WebRTCVideoView(video: video)
                        .overlay {
                            if video.frameAspectRatio != nil {
                                SessionMouseView(controller: controller, cursor: controller.videoCursor)
                                    .aspectRatio(video.aspectRatio, contentMode: .fit)
                                    .onHover(perform: controller.setPointerOverVideo)
                                    .onDisappear { controller.setPointerOverVideo(false) }
                            }
                        }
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

private struct SessionMouseView: NSViewRepresentable {
    let controller: ControllerSessionEngine
    let cursor: NSCursor?

    func makeNSView(context: Context) -> MouseSurface { MouseSurface(controller: controller) }
    func updateNSView(_ view: MouseSurface, context: Context) {
        guard view.cursor !== cursor else { return }
        view.cursor = cursor
        view.window?.invalidateCursorRects(for: view)
    }
    static func dismantleNSView(_ view: MouseSurface, coordinator: ()) { view.stop() }
}

private final class MouseSurface: NSView {
    private let controller: ControllerSessionEngine
    private var frameLink: CADisplayLink?
    var cursor: NSCursor?
    override var isFlipped: Bool { true }

    init(controller: ControllerSessionEngine) {
        self.controller = controller
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let cursor { addCursorRect(visibleRect, cursor: cursor) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stop()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        let link = displayLink(target: self, selector: #selector(displayFrame))
        link.add(to: .main, forMode: .common)
        frameLink = link
        NotificationCenter.default.addObserver(self, selector: #selector(lostFocus),
                                               name: NSWindow.didResignKeyNotification, object: window)
    }

    func stop() {
        guard let frameLink else { return }
        controller.releaseInput()
        frameLink.invalidate()
        self.frameLink = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
    }

    @objc private func displayFrame(_ link: CADisplayLink) { controller.displayFrame() }
    @objc private func lostFocus(_ notification: Notification) { controller.releaseInput() }

    private func forward(_ action: ControllerMouseEvent, _ event: NSEvent) {
        guard window?.isKeyWindow == true else { return }
        controller.mouse(action, at: convert(event.locationInWindow, from: nil), in: bounds)
    }

    override func mouseMoved(with event: NSEvent) { forward(.move, event) }
    override func mouseDragged(with event: NSEvent) { forward(.move, event) }
    override func rightMouseDragged(with event: NSEvent) { forward(.move, event) }
    override func mouseDown(with event: NSEvent) { forward(.down(.left, event.clickCount), event) }
    override func mouseUp(with event: NSEvent) { forward(.up(.left, event.clickCount), event) }
    override func rightMouseDown(with event: NSEvent) { forward(.down(.right, event.clickCount), event) }
    override func rightMouseUp(with event: NSEvent) { forward(.up(.right, event.clickCount), event) }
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
