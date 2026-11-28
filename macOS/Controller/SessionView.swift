import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

enum SessionZoom: String, CaseIterable {
    case fit = "适应窗口"
    case original = "原始大小"
}

struct SessionView<Video: View, Permissions: View>: View {
    let controller: ControllerSessionEngine
    let video: WebRTCVideo
    var isApplicationActive: () -> Bool = { NSApp.isActive }
    @State var zoom = SessionZoom.fit
    @State var toolbarVisible = false
    @ViewBuilder let videoContent: () -> Video
    @ViewBuilder let permissions: () -> Permissions

    private static var revealHeight: CGFloat { 8 }
    private static var hideDelay: Duration { .seconds(2) }

    @Environment(\.displayScale) private var displayScale
    @State private var localControls = NSHashTable<NSView>.weakObjects()
    @State private var pointerAtTop = false
    @State private var pointerOverToolbar = false
    @State private var showsKeyboardPermissions = false
    @State private var showsStatistics = false

    private var keepsToolbarVisible: Bool {
        pointerAtTop || pointerOverToolbar || showsKeyboardPermissions
    }

    var body: some View {
        GeometryReader { geometry in
            videoViewport(geometry.size)
                .overlay { sessionMessage }
                .overlay(alignment: .bottomLeading) { transferStatus }
                .overlay(alignment: .topTrailing) {
                    if controller.state.active { statisticsControls }
                }
                .overlay(alignment: .top) {
                    if controller.state.active && toolbarVisible { toolbar }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case let .active(point):
                        pointerAtTop = point.y >= 0 && point.y < Self.revealHeight
                    case .ended:
                        pointerAtTop = false
                    }
                }
        }
        .task(id: keepsToolbarVisible) {
            if keepsToolbarVisible {
                toolbarVisible = true
            } else if toolbarVisible {
                do { try await Task.sleep(for: Self.hideDelay) } catch { return }
                guard !Task.isCancelled else { return }
                toolbarVisible = false
            }
        }
        .onChange(of: controller.state.active) {
            if !controller.state.active {
                showsStatistics = false
                showsKeyboardPermissions = false
                pointerOverToolbar = false
                toolbarVisible = pointerAtTop
                zoom = .fit
            }
        }
    }

    private func videoViewport(_ viewport: CGSize) -> some View {
        let size: CGSize
        if zoom == .original, let frame = video.frameSize {
            size = CGSize(width: frame.width / displayScale, height: frame.height / displayScale)
        } else {
            size = ControllerSessionEngine.pictureRect(in: viewport, aspectRatio: video.aspectRatio).size
        }
        let allowsLocalPan = size.width > viewport.width || size.height > viewport.height
        return ScrollView([.horizontal, .vertical]) {
            videoContent()
                .frame(width: size.width, height: size.height)
                .overlay {
                    SessionMouseView(
                        controller: controller, video: video, cursor: controller.videoCursor,
                        frameAspectRatio: video.frameAspectRatio, allowsLocalPan: allowsLocalPan, localControls: localControls,
                        isApplicationActive: isApplicationActive
                    )
                    .onHover(perform: controller.setPointerOverVideo)
                    .onDisappear { controller.setPointerOverVideo(false) }
                }
                .frame(width: max(size.width, viewport.width), height: max(size.height, viewport.height))
        }
        .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
        .scrollIndicators(allowsLocalPan ? .visible : .hidden)
        .background(.black)
    }

    @ViewBuilder private var sessionMessage: some View {
        if let error = controller.hostPermissionError {
            ContentUnavailableView("无法开始会话", systemImage: "lock", description: Text(error))
                .foregroundStyle(.white)
        } else if let startedAt = controller.reconnectStartedAt {
            VStack(spacing: 12) {
                Text(SessionState.reconnecting.label).font(.headline)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let elapsed = startedAt.duration(to: .now).components.seconds
                    Text("已尝试 \(elapsed) 秒").monospacedDigit()
                }
                Button("取消") { Task { await controller.disconnect() } }
                    .buttonStyle(.bordered)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(0.62))
        } else if video.frameSize == nil || !controller.state.active {
            Text(controller.accessKeyError ?? controller.state.label)
                .foregroundStyle(.white)
                .allowsHitTesting(false)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 3) {
            keyboardControl
            clipboardControl
            Menu {
                ForEach(SessionShortcut.allCases, id: \.self) { shortcut in
                    Button(shortcut.title) { controller.sendShortcut(shortcut) }
                        .disabled(!controller.canSendShortcut(shortcut))
                }
            } label: {
                controlLabel("快捷键", "command")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(!controller.canSendShortcuts)
            .help(controller.canSendShortcuts ? "向主机发送快捷键" : "输入通道尚未连接")

            Menu {
                Picker("画面缩放", selection: $zoom) {
                    ForEach(SessionZoom.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
            } label: {
                controlLabel("画面缩放", "arrow.up.left.and.arrow.down.right")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("画面缩放：\(zoom.rawValue)。原始大小超出窗口时，拖动滚动条或按住 ⌥ 滚动查看。")

            Button { showsStatistics.toggle() } label: {
                controlLabel("统计", showsStatistics ? "chart.bar.fill" : "chart.bar")
            }
            .help(statisticsHelp)

            Button { Task { await controller.disconnect() } } label: {
                controlLabel("断开会话", "power")
            }
            .help("断开会话")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .background(controlRegion)
        .contentShape(Rectangle())
        .onHover { pointerOverToolbar = $0 }
        .padding(.top, 4)
    }

    private var controlRegion: some View {
        SessionControlRegion(controls: localControls).allowsHitTesting(false)
    }

    private func controlLabel(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon)
            .labelStyle(.iconOnly)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
    }

    private var keyboardControl: some View {
        let state = controller.sessionKeyboardControl
        let (icon, color, status, help) = switch state {
        case .authorizationRequired:
            ("lock.shield", Color.red, "辅助功能未授权", "点击授权辅助功能，右键查看权限与恢复操作")
        case .resetting:
            ("arrow.clockwise", Color.secondary, "正在重置辅助功能", "正在重置辅助功能")
        case .waiting:
            ("clock", Color.secondary, "等待键盘截获", "等待键盘截获，点击查看权限状态")
        case .captureFailed:
            ("exclamationmark.triangle", Color.red, "键盘截获失败", "键盘截获失败，点击查看权限与恢复操作")
        case .forwarding:
            ("keyboard.fill", Color.green, "键盘转发中", "键盘转发中，按 ⌃⌥⌘⎋ 切换")
        case .forwardingOff:
            ("keyboard", Color.secondary, "键盘转发已关闭", "键盘转发已关闭，按 ⌃⌥⌘⎋ 切换")
        }
        return Button {
            controller.activateSessionKeyboardControl { showsKeyboardPermissions.toggle() }
        } label: {
            controlLabel(state == .authorizationRequired ? "授权辅助功能" : "键盘捕获", icon)
                .foregroundStyle(color)
        }
        .disabled(state == .resetting)
        .accessibilityValue(status)
        .help(help)
        .contextMenu {
            Button("查看键盘截获和辅助功能") { showsKeyboardPermissions = true }
        }
        .popover(isPresented: $showsKeyboardPermissions, arrowEdge: .bottom) {
            permissions().padding(12)
        }
    }

    private var clipboardControl: some View {
        let enabled = controller.clipboardSyncEnabled
        let status = switch controller.clipboardSyncStatus {
        case .awaitingHost: enabled ? "正在开启，等待主机确认" : "正在关闭，等待主机确认"
        case .unavailable: "同步通道未连接"
        default: enabled ? "已开启" : "已关闭"
        }
        return Button { controller.setClipboardSyncEnabled(!enabled) } label: {
            controlLabel("剪贴板同步", enabled ? "clipboard.fill" : "clipboard")
                .foregroundStyle(enabled ? Color.accentColor : .primary)
        }
        .accessibilityValue(status)
        .help("剪贴板同步：\(status)")
    }

    private var statisticsHelp: String {
        "统计最近 \(InputEchoRTT.windowSeconds) 秒内收到的输入回显，显示往返延迟的平均值和最大值"
    }

    private var statisticsControls: some View {
        let unstable = controller.isNetworkUnstable
        let (color, quality) = switch (unstable, controller.sessionStatistics?.connectionQuality) {
        case (true, _): (Color.orange, "网络不稳定")
        case (false, .good): (Color.green, "良好")
        case (false, .fair): (Color.yellow, "一般")
        case (false, .poor): (Color.red, "较差")
        case (false, nil): (Color.yellow, "等待统计")
        }
        return VStack(alignment: .trailing, spacing: 8) {
            Button { showsStatistics.toggle() } label: {
                HStack(spacing: 5) {
                    Circle().fill(color).frame(width: 8, height: 8)
                    if unstable { Text(quality).font(.caption) }
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(.regularMaterial, in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(controlRegion)
            .accessibilityLabel("连接质量")
            .accessibilityValue(quality)
            .help("\(controller.state.label) · 连接质量：\(quality) · 点击查看统计")

            if showsStatistics {
                SessionStatisticsOverlay(controller: controller)
                    .frame(width: 200)
                    .background(controlRegion)
            }
        }
        .padding(8)
    }

    @ViewBuilder private var transferStatus: some View {
        if !controller.transferPresentation.activeFiles.isEmpty || controller.clipboardNotice != nil {
            VStack(alignment: .leading, spacing: 6) {
                FileTransferRows(presentation: controller.transferPresentation, cancel: controller.cancelFileTransfer)
                if let notice = controller.clipboardNotice {
                    Text(verbatim: notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .frame(maxWidth: 300, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .background(controlRegion)
            .padding(8)
        }
    }
}

private extension SessionShortcut {
    var title: String {
        let action = switch self {
        case .appSwitcher: "切换 App"
        case .spotlight: "聚焦搜索"
        case .inputSource: "切换输入法"
        case .forceQuit: "强制退出"
        case .lockScreen: "锁屏"
        case .captureScreen: "截取整个画面"
        case .captureSelection: "截取所选区域"
        }
        return "\(action)（\(keyCombinationLabel)）"
    }
}

struct SessionFileDropView<Content: View>: NSViewRepresentable {
    let controller: ControllerSessionEngine
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> FileDropSurface<Content> {
        FileDropSurface(rootView: content, controller: controller)
    }

    func updateNSView(_ view: FileDropSurface<Content>, context: Context) {
        view.hostingView.rootView = content
    }
}

final class FileDropSurface<Content: View>: NSView {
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

private struct SessionControlRegion: NSViewRepresentable {
    let controls: NSHashTable<NSView>

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        controls.add(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private struct SessionMouseView: NSViewRepresentable {
    let controller: ControllerSessionEngine
    let video: WebRTCVideo
    let cursor: NSCursor?
    let frameAspectRatio: CGFloat?
    let allowsLocalPan: Bool
    let localControls: NSHashTable<NSView>
    let isApplicationActive: () -> Bool

    func makeNSView(context: Context) -> MouseSurface {
        MouseSurface(controller: controller, video: video, localControls: localControls, isApplicationActive: isApplicationActive)
    }
    func updateNSView(_ view: MouseSurface, context: Context) {
        view.updatePicture(cursor: frameAspectRatio == nil ? nil : cursor)
        view.allowsLocalPan = allowsLocalPan
    }
    static func dismantleNSView(_ view: MouseSurface, coordinator: ()) { view.stop() }
}

private final class MouseSurface: NSView {
    private let controller: ControllerSessionEngine
    private let input: SessionMouseInput
    private var frameLink: CADisplayLink?
    private var clickMonitor: Any?
    private var cursor: NSCursor?
    private let localControls: NSHashTable<NSView>
    private let isApplicationActive: () -> Bool
    var allowsLocalPan = false
    private var focus: SessionMouseInput.Focus {
        guard window?.isKeyWindow == true else { return .windowNotKey }
        return isApplicationActive() ? .focused : .applicationInactive
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { focus == .focused }

    init(controller: ControllerSessionEngine, video: WebRTCVideo, localControls: NSHashTable<NSView>,
         isApplicationActive: @escaping () -> Bool) {
        self.controller = controller
        self.localControls = localControls
        self.isApplicationActive = isApplicationActive
        input = SessionMouseInput(controller: controller, frameAspectRatio: { video.frameAspectRatio })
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
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]) {
            [weak self] event in
            MainActor.assumeIsolated { self?.observeClick(event) }
            return event
        }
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
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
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
        let location = event.locationInWindow
        let position = convert(location, from: nil)
        let overLocalControl = isOverLocalControl(at: location)
        if case .move = action, focus == .focused {
            let usesLocalCursor = overLocalControl || !visibleRect.contains(position)
            (usesLocalCursor ? NSCursor.arrow : cursor ?? .arrow).set()
        }
        input.forward(action, at: position, in: bounds, focus: focus,
                      blocksForwarding: overLocalControl, visibleRect: visibleRect)
    }

    private func isOverLocalControl(at location: CGPoint) -> Bool {
        // AppKit tracking areas also report moves beneath SwiftUI overlays.
        localControls.allObjects.contains { control in
            guard control.window === window, !control.isHiddenOrHasHiddenAncestor else { return false }
            // An unclipped SwiftUI background can have a visibleRect larger than its bounds.
            let region = control.bounds.intersection(control.visibleRect)
            return region.contains(control.convert(location, from: nil))
        }
    }

    private func observeClick(_ event: NSEvent) {
        guard let window, event.window === window, let action = Self.buttonAction(for: event) else { return }
        let location = event.locationInWindow
        input.observeClick(action, at: convert(location, from: nil), in: bounds, focus: focus,
                           blocksForwarding: isOverLocalControl(at: location), visibleRect: visibleRect)
    }

    private func forwardButton(_ event: NSEvent) {
        if let action = Self.buttonAction(for: event) { forward(action, event) }
    }

    private static func buttonAction(for event: NSEvent) -> ControllerMouseEvent? {
        switch event.type {
        case .leftMouseDown: .down(.left, event.clickCount)
        case .leftMouseUp: .up(.left, event.clickCount)
        case .rightMouseDown: .down(.right, event.clickCount)
        case .rightMouseUp: .up(.right, event.clickCount)
        default: nil
        }
    }

    override func mouseMoved(with event: NSEvent) { forward(.move, event) }
    override func mouseDragged(with event: NSEvent) { forward(.drag, event) }
    override func rightMouseDragged(with event: NSEvent) { forward(.drag, event) }
    override func mouseDown(with event: NSEvent) { forwardButton(event) }
    override func mouseUp(with event: NSEvent) { forwardButton(event) }
    override func rightMouseDown(with event: NSEvent) { forwardButton(event) }
    override func rightMouseUp(with event: NSEvent) { forwardButton(event) }

    override func scrollWheel(with event: NSEvent) {
        let location = event.locationInWindow
        let position = convert(location, from: nil)
        input.scrollWheel(event, at: position, in: bounds, focus: focus,
                          blocksForwarding: !visibleRect.contains(position) || isOverLocalControl(at: location),
                          allowsLocalPan: allowsLocalPan) {
            super.scrollWheel(with: $0)
        }
    }
}
