import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @Environment(\.openWindow) private var openWindow
    @State private var controller: ControllerSessionEngine
    @State private var accessKey = ControllerAccessKey.load()
    @State private var showsStatistics = false
    private static let resumeHostArgument = "--resume-host"
    private let serverAddress = ServerAddress.resolve()
    private let video: WebRTCVideo

    init() {
        let video = WebRTCVideo()
        self.video = video
        let identity = InstallationIdentity(name: UserDefaults.standard.string(forKey: "controllerName"))
        let defaults = UserDefaults.standard
        let preferenceKey = "keyboardCapturePreferred"
        defaults.register(defaults: [preferenceKey: true])
        let arguments = ProcessInfo.processInfo.arguments
        let resumeHostID = arguments.firstIndex(of: Self.resumeHostArgument).flatMap {
            arguments.dropFirst($0 + 1).first
        }
        let controller = ControllerSessionEngine(
            name: identity.name, installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer,
            keyboardCapturePreferred: defaults.bool(forKey: preferenceKey),
            saveKeyboardCapturePreference: { defaults.set($0, forKey: preferenceKey) },
            resumeHostID: resumeHostID
        )
        video.onPictureReadyChanged = { [weak controller] ready in controller?.setSessionPictureReady(ready) }
        _controller = State(initialValue: controller)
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
                permissionRows(inSessionToolbar: false)
                    .padding()
            }
            .safeAreaInset(edge: .bottom) {
                if let error = controller.accessKeyError {
                    Text(error).padding(8)
                } else if case .disconnected = controller.state {
                    Text(controller.state.label).padding(8)
                }
            }
            .frame(minWidth: 360, minHeight: 300)
            .onAppear {
                controller.connect(to: serverAddress, accessKey: accessKey)
            }
            .onChange(of: controller.restoredSessionRequested) { _, requested in
                if requested { openWindow(id: "session") }
            }
        }

        Window("会话", id: "session") {
            VStack(spacing: 0) {
                sessionToolbar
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
            ControllerSettings(name: controller.name, accessKey: accessKey) { name, newAccessKey in
                if !accessKey.utf8.elementsEqual(newAccessKey.utf8) {
                    guard ControllerAccessKey.save(newAccessKey) else { return false }
                    accessKey = newAccessKey
                }
                UserDefaults.standard.set(name, forKey: "controllerName")
                controller.name = name
                controller.connect(to: serverAddress, accessKey: newAccessKey, retryRejectedAccessKey: true)
                return true
            }
        }
    }

    private func permissionRows(inSessionToolbar: Bool) -> some View {
        let forwardingLabel = controller.keyboardCaptureActive ? "转发中" : "转发已关闭"
        return VStack(alignment: .leading, spacing: 6) {
            PermissionRow("辅助功能", status: controller.accessibilityStatus) {
                HStack(spacing: 6) {
                    ForEach(controller.accessibilityActions, id: \.self) { action in
                        if action == .authorize {
                            if !inSessionToolbar { authorizeAccessibility(action.label) }
                        } else {
                            Button(action.label) {
                                Task { await controller.resetAccessibility() }
                            }
                            .accessibilityLabel("重置并重新授权辅助功能")
                        }
                    }
                }
                .disabled(controller.accessibilityResetInProgress)
            }
            PermissionRow("键盘截获", status: controller.keyboardCaptureStatus) {
                if inSessionToolbar && !controller.accessibilityGranted {
                    authorizeAccessibility("授权辅助功能")
                } else if controller.keyboardCaptureNeedsRestart {
                    Button(PermissionAction.restart.label + "控制端") {
                        let arguments = controller.sessionHostID.map { [Self.resumeHostArgument, $0] } ?? []
                        AppRelaunch.restart(arguments: arguments)
                    }
                    .disabled(controller.accessibilityResetInProgress)
                } else if inSessionToolbar {
                    HStack(spacing: 6) {
                        Text("⌃⌥⌘⎋")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Button {
                            controller.setKeyboardCapture(!controller.keyboardCaptureActive)
                        } label: {
                            Label(forwardingLabel, systemImage: controller.keyboardCaptureActive ? "keyboard.fill" : "keyboard")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!controller.keyboardCaptureAvailable)
                        .help("切换键盘转发")
                        .accessibilityHint("也可使用 Control + Option + Command + Esc 切换键盘转发")
                    }
                } else if controller.keyboardCaptureAvailable {
                    Text(forwardingLabel).foregroundStyle(.secondary)
                }
            }
            if let message = controller.accessibilityResetResult?.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func authorizeAccessibility(_ title: String) -> some View {
        Button(title) { controller.requestAccessibility() }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("授权辅助功能")
            .disabled(controller.accessibilityResetInProgress)
    }

    private var sessionToolbar: some View {
        VStack(spacing: 8) {
            permissionRows(inSessionToolbar: true)
            HStack {
                Text(controller.accessKeyError ?? controller.state.label)
                Spacer()
                Toggle(isOn: $showsStatistics) { Label("统计", systemImage: "chart.bar") }
                    .toggleStyle(.button)
                    .disabled(!controller.state.active)
                    .help("输入回显 RTT 统计最近 \(InputEchoRTT.windowSeconds) 秒内收到的回显，显示平均值和最大值")
                Button("断开会话") { Task { await controller.disconnect() } }
                    .disabled(!controller.state.active)
            }
        }
        .padding(8)
        .background(.bar)
    }

    private var sessionVideo: some View {
        GeometryReader { geometry in
            let picture = ControllerSessionEngine.pictureRect(in: geometry.size, aspectRatio: video.aspectRatio)
            WebRTCVideoView(video: video)
                .frame(width: picture.width, height: picture.height)
                .overlay {
                    SessionMouseView(
                        controller: controller, video: video, cursor: controller.videoCursor,
                        frameAspectRatio: video.frameAspectRatio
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
    let video: WebRTCVideo
    let cursor: NSCursor?
    let frameAspectRatio: CGFloat?

    func makeNSView(context: Context) -> MouseSurface { MouseSurface(controller: controller, video: video) }
    func updateNSView(_ view: MouseSurface, context: Context) {
        view.updatePicture(cursor: frameAspectRatio == nil ? nil : cursor)
    }
    static func dismantleNSView(_ view: MouseSurface, coordinator: ()) { view.stop() }
}

private final class MouseSurface: NSView {
    private let controller: ControllerSessionEngine
    private let input: SessionMouseInput
    private var frameLink: CADisplayLink?
    private var cursor: NSCursor?
    private var focus: SessionMouseInput.Focus {
        guard window?.isKeyWindow == true else { return .windowNotKey }
        return NSApp.isActive ? .focused : .applicationInactive
    }

    override var isFlipped: Bool { true }

    init(controller: ControllerSessionEngine, video: WebRTCVideo) {
        self.controller = controller
        input = SessionMouseInput(controller: controller, video: video)
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    func updatePicture(cursor: NSCursor?) {
        if window != nil { updateFocus() }
        guard self.cursor !== cursor else { return }
        self.cursor = cursor
        window?.invalidateCursorRects(for: self)
    }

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
        input.stop()
        frameLink.invalidate()
        self.frameLink = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func displayFrame(_ link: CADisplayLink) { controller.displayFrame() }
    @objc private func updateFocus(_: Notification? = nil) {
        input.updateFocus(focus)
    }

    private func forward(_ action: ControllerMouseEvent, _ event: NSEvent) {
        input.forward(action, at: convert(event.locationInWindow, from: nil), in: bounds, focus: focus)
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
    @State var name: String
    @State var accessKey: String
    @State private var saveFailed = false
    let save: (String, String) -> Bool

    var body: some View {
        Form {
            TextField("控制端名称", text: $name)
            SecureField("访问密钥", text: $accessKey)
            if saveFailed {
                Text("无法保存访问密钥。").foregroundStyle(.red)
            }
            Button("保存") {
                saveFailed = !save(name.trimmingCharacters(in: .whitespacesAndNewlines), accessKey)
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding()
        .frame(width: 440)
    }
}
