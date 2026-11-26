import AppKit
import ControllerCore
import RemoteCore
import Security
import SwiftUI

@main
struct ControllerApp: App {
    @AppStorage("serverAddress") private var serverAddress = SignalingSocket.defaultAddress
    @Environment(\.openWindow) private var openWindow
    @State private var controller: ControllerSessionEngine
    @State private var accessKey = ControllerAccessKey.load()
    @State private var showsStatistics = false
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
                switch controller.state {
                case .disconnected, .accessKeyInvalid:
                    Text(controller.state.label).padding(8)
                default:
                    EmptyView()
                }
            }
            .frame(minWidth: 360, minHeight: 300)
            .onChange(of: serverAddress, initial: true) {
                controller.connect(to: serverAddress, accessKey: accessKey)
            }
        }

        Window("会话", id: "session") {
            VStack {
                HStack {
                    Text(controller.state.label)
                    Spacer()
                    Toggle(isOn: $showsStatistics) { Label("统计", systemImage: "chart.bar") }
                        .toggleStyle(.button)
                        .disabled(!controller.state.active)
                        .help("输入回显 RTT 统计最近 \(InputEchoRTT.windowSeconds) 秒内收到的回显，显示平均值和最大值")
                    Button {
                        controller.setKeyboardCapture(!controller.keyboardCaptureActive)
                    } label: {
                        Label(controller.keyboardCaptureActive ? "键盘捕获已开启" : "键盘捕获已关闭",
                              systemImage: controller.keyboardCaptureActive ? "keyboard.fill" : "keyboard")
                    }
                    .disabled(!controller.keyboardCaptureAvailable)
                    .help("使用 Control + Option + Command + Esc 切换键盘捕获")
                    Button("断开会话") { Task { await controller.disconnect() } }
                        .disabled(!controller.state.active)
                }
                .padding(8)
                if let error = controller.hostPermissionError {
                    ContentUnavailableView("无法开始会话", systemImage: "lock", description: Text(error))
                } else {
                    GeometryReader { geometry in
                        let showsPanel = showsStatistics && controller.state.active
                        let compact = geometry.size.width < 520 || geometry.size.height < 280
                        let panelWidth: CGFloat = 164

                        sessionVideo
                            .padding(.trailing, showsPanel && compact ? panelWidth : 0)
                            .overlay(alignment: .topTrailing) {
                                if showsPanel {
                                    SessionStatisticsOverlay(controller: controller)
                                        .padding(8)
                                        .frame(width: compact ? panelWidth : nil, alignment: .trailing)
                                        .allowsHitTesting(false)
                                }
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
            .frame(minWidth: 320, minHeight: showsStatistics ? 224 : 180)
            .windowFullScreenBehavior(.enabled)
            .onChange(of: controller.state.active) {
                if !controller.state.active { showsStatistics = false }
            }
            .onDisappear {
                showsStatistics = false
                Task { await controller.disconnect() }
            }
        }
        .defaultSize(width: 960, height: 540)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            ControllerSettings(serverAddress: serverAddress, name: controller.name, accessKey: accessKey) {
                address, name, newAccessKey in
                if !accessKey.utf8.elementsEqual(newAccessKey.utf8) {
                    guard ControllerAccessKey.save(newAccessKey) else { return false }
                    accessKey = newAccessKey
                }
                UserDefaults.standard.set(name, forKey: "controllerName")
                controller.name = name
                serverAddress = address
                controller.connect(to: address, accessKey: newAccessKey)
                return true
            }
        }
    }

    private var sessionVideo: some View {
        GeometryReader { geometry in
            let picture = ControllerSessionEngine.pictureRect(in: geometry.size, aspectRatio: video.aspectRatio)
            let hasPicture = video.frameAspectRatio != nil
            WebRTCVideoView(video: video)
                .frame(width: picture.width, height: picture.height)
                .overlay {
                    SessionMouseView(
                        controller: controller, cursor: hasPicture ? controller.videoCursor : nil, hasPicture: hasPicture
                    )
                    .onHover(perform: controller.setPointerOverVideo)
                    .onDisappear { controller.setPointerOverVideo(false) }
                }
                .position(x: picture.midX, y: picture.midY)
        }
        .background(.black)
    }
}

private struct SessionStatisticsOverlay: View {
    let controller: ControllerSessionEngine
    @State private var statistics: ControllerSessionStatistics?
    @State private var inputEchoRTT: InputEchoRTT?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
            metric("帧率", value(statistics?.framesPerSecond, unit: "fps"))
            metric("码率", value(statistics?.bitrateBitsPerSecond.map { $0 / 1_000_000 }, unit: "Mb/s"))
            metric("丢包", statistics?.packetLoss?.formatted(.percent.precision(.fractionLength(1))) ?? "—")
            metric("WebRTC RTT", value(statistics?.roundTripTimeMilliseconds, unit: "ms"))
            metric("连接路径", pathLabel)
            metric("输入回显平均", milliseconds(inputEchoRTT?.average))
            metric("输入回显最大", milliseconds(inputEchoRTT?.maximum))
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .task {
            controller.resetStatisticsSampling()
            while !Task.isCancelled {
                let updated = await controller.sampleStatistics()
                guard !Task.isCancelled else { return }
                statistics = updated
                inputEchoRTT = controller.inputEchoRTT
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var pathLabel: String {
        switch statistics?.path {
        case .direct: "直连"
        case .relay: "中继"
        case nil: "—"
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).gridColumnAlignment(.trailing)
        }
    }

    private func value(_ number: Double?, unit: String) -> String {
        guard let number else { return "—" }
        return "\(number.formatted(.number.precision(.fractionLength(1)))) \(unit)"
    }

    private func milliseconds(_ duration: Duration?) -> String {
        guard let duration else { return "—" }
        let (seconds, attoseconds) = duration.components
        return value(Double(seconds) * 1_000 + Double(attoseconds) / 1e15, unit: "ms")
    }
}

private struct SessionMouseView: NSViewRepresentable {
    let controller: ControllerSessionEngine
    let cursor: NSCursor?
    let hasPicture: Bool

    func makeNSView(context: Context) -> MouseSurface { MouseSurface(controller: controller) }
    func updateNSView(_ view: MouseSurface, context: Context) {
        view.hasPicture = hasPicture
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
    var hasPicture = false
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
        guard hasPicture, window?.isKeyWindow == true, NSApp.isActive else { return }
        controller.mouse(action, at: convert(event.locationInWindow, from: nil), in: bounds)
    }

    override func mouseMoved(with event: NSEvent) { forward(.move, event) }
    override func mouseDragged(with event: NSEvent) { forward(.move, event) }
    override func rightMouseDragged(with event: NSEvent) { forward(.move, event) }
    override func mouseDown(with event: NSEvent) { forward(.down(.left, event.clickCount), event) }
    override func mouseUp(with event: NSEvent) { forward(.up(.left, event.clickCount), event) }
    override func rightMouseDown(with event: NSEvent) { forward(.down(.right, event.clickCount), event) }
    override func rightMouseUp(with event: NSEvent) { forward(.up(.right, event.clickCount), event) }

    override func scrollWheel(with event: NSEvent) {
        if let scroll = ControllerMouseEvent(scrollWheel: event) { forward(scroll, event) }
    }
}

private struct ControllerSettings: View {
    @State var serverAddress: String
    @State var name: String
    @State var accessKey: String
    @State private var saveFailed = false
    let save: (String, String, String) -> Bool

    var body: some View {
        Form {
            TextField("控制端名称", text: $name)
            TextField("Go 服务地址", text: $serverAddress, prompt: Text("http://mac-mini.local:8080"))
            SecureField("访问密钥", text: $accessKey)
            if saveFailed {
                Text("无法保存访问密钥。").foregroundStyle(.red)
            }
            Button("保存") {
                saveFailed = !save(serverAddress, name.trimmingCharacters(in: .whitespacesAndNewlines), accessKey)
            }
            .disabled(serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                      name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
        .frame(width: 440)
    }
}

private enum ControllerAccessKey {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.dkeepersun.macdesktop.controller",
            kSecAttrAccount as String: "accessKey",
        ]
    }

    static func load() -> String {
        var attributes = query
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ key: String) -> Bool {
        let attributes = query
        if key.isEmpty {
            let status = SecItemDelete(attributes as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }

        let data = Data(key.utf8)
        let values = [kSecValueData as String: data]
        let status = SecItemUpdate(attributes as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }

        var item = attributes
        item[kSecValueData as String] = data
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem {
            return SecItemUpdate(attributes as CFDictionary, values as CFDictionary) == errSecSuccess
        }
        return added == errSecSuccess
    }
}
