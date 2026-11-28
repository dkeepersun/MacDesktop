import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @NSApplicationDelegateAdaptor(ControllerAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var accessKey = ControllerAccessKey.load()
    @State private var showsStatistics = false
    private let serverAddress = ServerAddress.resolve()

    private var controller: ControllerSessionEngine { appDelegate.controller }
    private var video: WebRTCVideo { appDelegate.video }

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
                    .disabled(!host.online || controller.state == .reconnecting)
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
        }
        .onChange(of: controller.hasRestoredSessionWindowRequest) {
            if !appDelegate.isTerminating, controller.takeRestoredSessionWindowRequest() {
                openWindow(id: "session")
            }
        }

        Window("会话", id: "session") {
            SessionFileDropView(controller: controller) {
                VStack(spacing: 0) {
                    sessionToolbar
                    if let error = controller.hostPermissionError {
                        ContentUnavailableView("无法开始会话", systemImage: "lock", description: Text(error))
                    } else {
                        GeometryReader { geometry in
                            let showsPanel = showsStatistics && controller.state.active
                            let compact = geometry.size.width < 520 || geometry.size.height < 360
                            let panelWidth: CGFloat = 208

                            sessionVideo
                                .padding(.trailing, showsPanel && compact ? panelWidth : 0)
                                .overlay(alignment: .topTrailing) {
                                    if showsPanel {
                                        SessionStatisticsOverlay(controller: controller)
                                            .padding(8)
                                            .frame(width: panelWidth, alignment: .trailing)
                                            .frame(maxHeight: geometry.size.height, alignment: .top)
                                    }
                                }
                        }
                        .overlay {
                            if let startedAt = controller.reconnectStartedAt {
                                reconnectOverlay(startedAt: startedAt)
                            }
                        }
                    }
                }
            }
            .overlay {
                if let drag = controller.fileDrag {
                    ZStack {
                        Color.black.opacity(0.5)
                        Label(drag == .copy ? "松手传到主机" : "仅支持复制", systemImage: "arrow.down.document")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(minWidth: 320, minHeight: showsStatistics ? 224 : 180)
            .windowFullScreenBehavior(.enabled)
            .onChange(of: controller.state.active) {
                if !controller.state.active { showsStatistics = false }
            }
            .onChange(of: controller.state) { previous, current in
                if previous == .reconnecting, !current.active, !appDelegate.isTerminating,
                   let window = appDelegate.sessionWindow {
                    openWindow(id: "controller")
                    window.close()
                }
            }
            .onDisappear { showsStatistics = false }
            .background(SessionWindowReference { appDelegate.sessionWindow = $0 }.allowsHitTesting(false))
        }
        .defaultSize(width: 960, height: 540)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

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
                        appDelegate.restartForKeyboardCapture()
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
                        .accessibilityHint("也可同时按下控制键、选项键、命令键和退出键切换键盘转发")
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
                Toggle(isOn: Binding(
                    get: { controller.clipboardSyncEnabled },
                    set: { controller.setClipboardSyncEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("剪贴板同步")
                        if let status = clipboardSyncStatusLabel {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.switch)
                Toggle(isOn: $showsStatistics) { Label("统计", systemImage: "chart.bar") }
                    .toggleStyle(.button)
                    .disabled(!controller.state.active)
                    .help("统计最近 \(InputEchoRTT.windowSeconds) 秒内收到的输入回显，显示往返延迟的平均值和最大值")
                Button("断开会话") { Task { await controller.disconnect() } }
                    .disabled(!controller.state.active)
            }
            FileTransferRows(presentation: controller.transferPresentation, cancel: controller.cancelFileTransfer)
            if let notice = controller.clipboardNotice {
                Text(verbatim: notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.bar)
    }

    private var clipboardSyncStatusLabel: String? {
        switch controller.clipboardSyncStatus {
        case .awaitingHost:
            controller.clipboardSyncEnabled ? "正在开启，等待主机确认" : "正在关闭，等待主机确认"
        case .unavailable where controller.state.active:
            "同步通道未连接"
        default:
            nil
        }
    }

    private func reconnectOverlay(startedAt: ContinuousClock.Instant) -> some View {
        VStack(spacing: 12) {
            Text(SessionState.reconnecting.label)
                .font(.headline)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let elapsed = startedAt.duration(to: .now).components.seconds
                Text("已尝试 \(elapsed) 秒")
                    .monospacedDigit()
            }
            Button("取消") { Task { await controller.disconnect() } }
                .buttonStyle(.bordered)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.62))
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

@MainActor
private final class ControllerAppDelegate: NSObject, NSApplicationDelegate {
    private static let resumeHostArgument = "--resume-host"
    private static let resumeHostKey = "resumeHostAfterLastWindowClosed"
    let controller: ControllerSessionEngine
    let video: WebRTCVideo
    weak var sessionWindow: NSWindow?
    private enum Termination { case running, closingLastWindow, quitting, ready }
    private var termination = Termination.running
    var isTerminating: Bool { termination != .running }

    override init() {
        let video = WebRTCVideo()
        self.video = video
        let defaults = UserDefaults.standard
        let identity = InstallationIdentity(name: defaults.string(forKey: "controllerName"))
        let preferenceKey = "keyboardCapturePreferred"
        let clipboardPreferenceKey = "clipboardSyncEnabled"
        defaults.register(defaults: [preferenceKey: true, clipboardPreferenceKey: true])

        let savedHostID = defaults.string(forKey: Self.resumeHostKey)
        defaults.removeObject(forKey: Self.resumeHostKey)
        let arguments = ProcessInfo.processInfo.arguments
        let requestedHostID = arguments.firstIndex(of: Self.resumeHostArgument).flatMap {
            arguments.dropFirst($0 + 1).first
        }
        let controller = ControllerSessionEngine(
            name: identity.name, installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer,
            keyboardCapturePreferred: defaults.bool(forKey: preferenceKey),
            saveKeyboardCapturePreference: { defaults.set($0, forKey: preferenceKey) },
            savedHostID: savedHostID, resumeHostID: requestedHostID,
            renderIntervalSeconds: { video.renderIntervalSeconds },
            clipboard: SystemClipboard.general,
            fileTransfers: FileTransferConfiguration(receivingFolder: LocalReceivingFolder.standard(for: .controller),
                                                     confirmLargeFiles: FileTransferConfirmation.ask),
            clipboardSyncEnabled: defaults.bool(forKey: clipboardPreferenceKey),
            saveClipboardSyncPreference: { defaults.set($0, forKey: clipboardPreferenceKey) }
        )
        self.controller = controller
        super.init()
        video.onPictureReadyChanged = { [weak controller] ready in controller?.setSessionPictureReady(ready) }
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose),
                                               name: NSWindow.willCloseNotification, object: nil)
    }

    func restartForKeyboardCapture() {
        let arguments = controller.sessionHostID.map { [Self.resumeHostArgument, $0] } ?? []
        AppRelaunch.restart(arguments: arguments)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard !isTerminating else { return false }
        termination = .closingLastWindow
        // AppKit's termination run loop can block main-actor cleanup started from the main queue.
        Task {
            await prepareToTerminate(afterLastWindowClosed: true)
            termination = .ready
            sender.terminate(nil)
        }
        return false
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard !isTerminating, let window = notification.object as? NSWindow, window === sessionWindow else { return }
        let isLastWindow = !NSApp.windows.contains {
            $0 !== window && !($0 is NSPanel) && ($0.isVisible || $0.isMiniaturized)
        }
        sessionWindow = nil
        controller.sessionWindowClosed(isLastWindow: isLastWindow)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch termination {
        case .ready: return .terminateNow
        case .closingLastWindow: return .terminateCancel
        case .quitting: return .terminateLater
        case .running: break
        }
        termination = .quitting
        Task {
            await prepareToTerminate(afterLastWindowClosed: false)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func prepareToTerminate(afterLastWindowClosed: Bool) async {
        let hostID = await controller.shutdown(afterLastWindowClosed: afterLastWindowClosed)
        UserDefaults.standard.set(hostID, forKey: Self.resumeHostKey)
    }
}

private struct SessionWindowReference: NSViewRepresentable {
    let register: (NSWindow) -> Void

    func makeNSView(context: Context) -> WindowReference { WindowReference(register: register) }
    func updateNSView(_ view: WindowReference, context: Context) {}

    final class WindowReference: NSView {
        let register: (NSWindow) -> Void

        init(register: @escaping (NSWindow) -> Void) {
            self.register = register
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { register(window) }
        }
    }
}

private struct SessionFileDropView<Content: View>: NSViewRepresentable {
    let controller: ControllerSessionEngine
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> FileDropSurface<Content> {
        FileDropSurface(rootView: content, controller: controller)
    }

    func updateNSView(_ view: FileDropSurface<Content>, context: Context) {
        view.hostingView.rootView = content
    }
}

private final class FileDropSurface<Content: View>: NSView {
    let hostingView: NSHostingView<Content>
    private let controller: ControllerSessionEngine
    private var dragSequence: Int?
    private let readingOptions: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    init(rootView: Content, controller: ControllerSessionEngine) {
        self.controller = controller
        hostingView = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        hostingView.sizingOptions = []
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let allowsCopy = sender.draggingSourceOperationMask.contains(.copy)
        guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: readingOptions),
              controller.beginFileDrag(allowsCopy: allowsCopy) else { return [] }
        dragSequence = sender.draggingSequenceNumber
        return allowsCopy ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard dragSequence == sender.draggingSequenceNumber,
              controller.updateFileDrag(allowsCopy: sender.draggingSourceOperationMask.contains(.copy)) else { return [] }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if sender == nil || dragSequence == sender?.draggingSequenceNumber { clearDrag() }
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        if dragSequence == sender.draggingSequenceNumber { clearDrag() }
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        draggingUpdated(sender) == .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard draggingUpdated(sender) == .copy else { return false }
        defer { clearDrag() }
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                               options: readingOptions) as? [URL] else { return false }
        return controller.dropFiles(urls)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { clearDrag() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func clearDrag() {
        guard dragSequence != nil else { return }
        dragSequence = nil
        controller.cancelFileDrag()
    }
}

private struct SessionStatisticsOverlay: View {
    let controller: ControllerSessionEngine
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let statistics = controller.sessionStatistics {
                ViewThatFits(in: .vertical) {
                    metricGrid(statistics)
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false)
                    ScrollView { metricGrid(statistics) }
                }
                Button(copied ? "已复制诊断信息" : "复制诊断信息") {
                    let text = statistics.diagnosticsText(inputEchoRTT: controller.inputEchoRTT)
                    Task { copied = await SystemClipboard.general.copyText(text) }
                }
            } else {
                Text("正在获取统计…")
                    .allowsHitTesting(false)
            }
        }
        .font(.caption.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(6)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(.regularMaterial)
                .allowsHitTesting(false)
        }
    }

    private func metricGrid(_ statistics: ControllerSessionStatistics) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
            metricRows(statistics.connectionFields(inputEchoRTT: controller.inputEchoRTT))
            Divider().gridCellUnsizedAxes(.horizontal).gridCellColumns(2)
            Text("画面延迟")
                .fontWeight(.semibold)
                .accessibilityAddTraits(.isHeader)
                .gridCellColumns(2)
            metricRows(statistics.videoLatencyFields)
        }
    }

    private func metricRows(_ fields: [(label: String, value: String)]) -> some View {
        ForEach(fields.indices, id: \.self) { index in
            GridRow {
                Text(fields[index].label).foregroundStyle(.secondary)
                Text(fields[index].value).gridColumnAlignment(.trailing)
            }
        }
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

    @objc private func displayFrame(_: CADisplayLink) { controller.displayFrame() }
    @objc private func updateFocus(_: Notification? = nil) {
        input.updateFocus(focus)
    }

    private func forward(_ action: ControllerMouseEvent, _ event: NSEvent) {
        input.forward(action, at: convert(event.locationInWindow, from: nil), in: bounds, focus: focus)
    }

    override func mouseMoved(with event: NSEvent) { forward(.move, event) }
    override func mouseDragged(with event: NSEvent) { forward(.drag, event) }
    override func rightMouseDragged(with event: NSEvent) { forward(.drag, event) }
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
