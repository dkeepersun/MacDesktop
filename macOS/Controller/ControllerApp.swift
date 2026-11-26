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
            .frame(minWidth: 360, minHeight: 240)
            .onChange(of: serverAddress, initial: true) {
                controller.connect(to: serverAddress)
            }
        }

        Window("会话", id: "session") {
            WebRTCVideoView(video: video)
                .overlay {
                    SessionMouseView(controller: controller, hasPicture: video.frameAspectRatio != nil)
                        .aspectRatio(video.aspectRatio, contentMode: .fit)
                }
                .frame(minWidth: 320, minHeight: 180)
                .toolbar {
                    ToolbarItem {
                        Button {
                            controller.setKeyboardCapture(!controller.keyboardCaptureActive)
                        } label: {
                            Label(controller.keyboardCaptureActive ? "键盘捕获已开启" : "键盘捕获已关闭",
                                  systemImage: controller.keyboardCaptureActive ? "keyboard.fill" : "keyboard")
                                .labelStyle(.titleAndIcon)
                        }
                        .disabled(!controller.keyboardCaptureAvailable)
                        .help("使用 Control + Option + Command + Esc 切换键盘捕获")
                    }
                }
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

private struct SessionMouseView: NSViewRepresentable {
    let controller: ControllerSessionEngine
    let hasPicture: Bool

    func makeNSView(context: Context) -> MouseSurface { MouseSurface(controller: controller) }
    func updateNSView(_ view: MouseSurface, context: Context) { view.hasPicture = hasPicture }
    static func dismantleNSView(_ view: MouseSurface, coordinator: ()) { view.stop() }
}

private final class MouseSurface: NSView {
    private let controller: ControllerSessionEngine
    private var frameLink: CADisplayLink?
    var hasPicture = false
    override var isFlipped: Bool { true }

    init(controller: ControllerSessionEngine) {
        self.controller = controller
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { hasPicture ? super.hitTest(point) : nil }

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
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus),
                                               name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus),
                                               name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        updateFocus()
    }

    func stop() {
        guard let frameLink else { return }
        controller.setSessionWindowFocused(false)
        frameLink.invalidate()
        self.frameLink = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func displayFrame(_ link: CADisplayLink) { controller.displayFrame() }
    @objc private func updateFocus(_: Notification? = nil) {
        controller.setSessionWindowFocused(window?.isKeyWindow == true && NSApp.isActive)
    }

    private func forward(_ action: ControllerMouseEvent, _ event: NSEvent) {
        guard hasPicture, window?.isKeyWindow == true else { return }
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
