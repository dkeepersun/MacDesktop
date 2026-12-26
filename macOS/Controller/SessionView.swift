import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

struct SessionCommands: Commands {
    let controller: ControllerSessionEngine
    let window: SessionWindow?

    var body: some Commands {
        // Everything the session window offers besides its three standard buttons.
        CommandMenu("会话") {
            let presentation = window?.presentation
            let active = window != nil && controller.state.active
            Toggle("键盘捕获", isOn: Binding(get: { controller.keyboardCaptureActive }, set: { _ in
                controller.activateSessionKeyboardControl { presentation?.showsKeyboardPermissions.toggle() }
            }))
            .keyboardShortcut(.escape, modifiers: [.control, .option, .command])
            .disabled(!active || controller.sessionKeyboardControl == .resetting)
            Button("键盘截获和辅助功能…") { presentation?.showsKeyboardPermissions = true }
                .disabled(!active)
            Toggle("剪贴板同步", isOn: Binding(get: { controller.clipboardSyncEnabled },
                                             set: { _ in window?.perform(.clipboardSync) }))
                .keyboardShortcut(SessionLocalShortcut.clipboardSync.menuShortcut)
                .disabled(!active)
            Menu("发送快捷键") { sessionShortcutItems(controller) }
                .disabled(!active || !controller.canSendShortcuts)
            Toggle("按原始大小显示", isOn: Binding(get: { presentation?.effectiveZoom == .original },
                                              set: { _ in window?.perform(.originalSize) }))
                .keyboardShortcut(SessionLocalShortcut.originalSize.menuShortcut)
                .disabled(!active || presentation?.isFullScreen == true)
            Menu("画面优先") { sessionPriorityPicker(controller) }
                .disabled(!active)
            Toggle("显示统计", isOn: Binding(get: { presentation?.showsStatistics ?? false },
                                           set: { _ in window?.perform(.statistics) }))
                .keyboardShortcut(SessionLocalShortcut.statistics.menuShortcut)
                .disabled(!active)

            Divider()

            Button(presentation?.isFullScreen == true ? "退出全屏" : "全屏") { window?.perform(.fullScreen) }
                .keyboardShortcut(SessionLocalShortcut.fullScreen.menuShortcut)
                .disabled(window == nil)
            Button("断开会话") { window?.perform(.disconnect) }
                .keyboardShortcut(SessionLocalShortcut.disconnect.menuShortcut)
                .disabled(!active)
        }
    }
}

private extension SessionLocalShortcut {
    var menuShortcut: KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(Character(rawValue)), modifiers: [.control, .command])
    }
}

@MainActor @ViewBuilder
private func sessionShortcutItems(_ controller: ControllerSessionEngine) -> some View {
    ForEach(SessionShortcut.allCases, id: \.self) { shortcut in
        Button(shortcut.title) { controller.sendShortcut(shortcut) }
            .disabled(!controller.canSendShortcut(shortcut))
    }
}

@MainActor
private func sessionPriorityPicker(_ controller: ControllerSessionEngine) -> some View {
    Picker("画面优先", selection: Binding(get: { controller.videoPriority }, set: controller.setVideoPriority)) {
        ForEach(SessionVideoPriority.allCases, id: \.self) { priority in
            Text(priority.title).tag(priority)
        }
    }
}

struct SessionWindowContent<Video: View, Permissions: View>: View {
    let controller: ControllerSessionEngine
    let video: WebRTCVideo
    let presentation: SessionPresentation
    var isApplicationActive: () -> Bool = { NSApp.isActive }
    /// 「关闭窗口」 once the session is over (DKS-543). Nothing else closes the window when a session ends: it stays
    /// with 「重新连接」 and 「关闭窗口」 however the session ended, also after a reconnect that ran out (DKS-595).
    let closeWindow: () -> Void
    @ViewBuilder let videoContent: () -> Video
    @ViewBuilder let permissions: () -> Permissions

    var body: some View {
        SessionFileDropView(controller: controller) {
            SessionView(controller: controller, video: video, presentation: presentation,
                        isApplicationActive: isApplicationActive, closeWindow: closeWindow,
                        videoContent: videoContent, permissions: permissions)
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
    }
}

/// The coordinate space of the session view, which the control bar and the pointer tracker share (DKS-545).
private let sessionViewSpace = "SessionView"

struct SessionView<Video: View, Permissions: View>: View {
    let controller: ControllerSessionEngine
    let video: WebRTCVideo
    @Bindable var presentation: SessionPresentation
    var isApplicationActive: () -> Bool = { NSApp.isActive }
    let closeWindow: () -> Void
    @ViewBuilder let videoContent: () -> Video
    @ViewBuilder let permissions: () -> Permissions

    @Environment(\.displayScale) private var displayScale
    @State private var showsLockPrevention = false
    @State private var localControls = NSHashTable<NSView>.weakObjects()
    /// The host's notice about a display changed on the Mac mini, kept a moment after the switch so it can be read.
    @State private var displayNotice: HostDisplayChange?
    /// Where the control bar is, in the picture's coordinates, while it shows.
    @State private var controlBarFrame = CGRect.null

    private var showsControlBar: Bool { controller.state.active && presentation.controlBar.isShown }

    var body: some View {
        GeometryReader { geometry in
            videoViewport(geometry.size)
                .background {
                    SessionPointerTracker { location in
                        guard controller.state.active else { return }
                        let pointer = location.map {
                            SessionControlBar.pointer(distanceFromTop: $0.y,
                                                      topInset: presentation.fullScreenTopInset ?? 0,
                                                      overBar: showsControlBar && controlBarFrame.contains($0))
                        }
                        // Most moves change nothing; only a change redraws the session view.
                        var bar = presentation.controlBar
                        bar.pointerMoved(pointer ?? .elsewhere, at: .now)
                        if bar != presentation.controlBar { presentation.controlBar = bar }
                    }
                }
                .overlay { sessionMessage }
                .overlay(alignment: .top) { displayChangeNotice }
                .overlay(alignment: .topLeading) { networkNotice }
                .overlay(alignment: .bottomLeading) { transferStatus }
                .overlay(alignment: .topTrailing) {
                    if controller.state.active && presentation.showsStatistics {
                        SessionStatisticsOverlay(controller: controller, presentation: presentation)
                            .frame(width: 200)
                            .background(controlRegion)
                            .padding(8)
                            .padding(.top, presentation.fullScreenTopInset ?? 0)
                    }
                }
                .overlay(alignment: .top) { controlBar }
                .popover(isPresented: $presentation.showsKeyboardPermissions) {
                    permissions().padding(12)
                }
        }
        .coordinateSpace(.named(sessionViewSpace))
        .onChange(of: controller.state.active) {
            if !controller.state.active {
                presentation.resetForNextSession()
                displayNotice = nil
            }
        }
        .task(id: presentation.controlBar.deadline) {
            guard let deadline = presentation.controlBar.deadline else { return }
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            presentation.controlBar.update(at: .now)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            presentation.controlBar.menuTracking(true, at: .now)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            presentation.controlBar.menuTracking(false, at: .now)
        }
        .onChange(of: controller.isVideoPaused, initial: true) {
            video.pausesRendering = controller.isVideoPaused
        }
        .task(id: controller.hostDisplayChange) {
            if let change = controller.hostDisplayChange {
                displayNotice = change
                return
            }
            guard displayNotice != nil else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            displayNotice = nil
        }
    }

    private func videoViewport(_ viewport: CGSize) -> some View {
        let size: CGSize
        if presentation.effectiveZoom == .original, let frame = video.frameSize {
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
                        frameAspectRatio: video.frameAspectRatio, allowsLocalPan: allowsLocalPan,
                        panMode: presentation.preferences.originalSizePan, localControls: localControls,
                        isApplicationActive: isApplicationActive
                    )
                    .onHover(perform: controller.setPointerOverVideo)
                    .onDisappear { controller.setPointerOverVideo(false) }
                }
                .frame(width: max(size.width, viewport.width), height: max(size.height, viewport.height))
                .background {
                    if !presentation.isFullScreen && (size.width < viewport.width || size.height < viewport.height) {
                        SessionWindowBackground()
                    }
                }
        }
        .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
        .scrollIndicators(allowsLocalPan ? .visible : .hidden)
        .background(.black)
    }

    @ViewBuilder private var displayChangeNotice: some View {
        if controller.state.active, let notice = displayNotice {
            Label(notice.title, systemImage: "display")
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                // Moves down while the control bar shows, which would cover it.
                .padding(.top, 12 + (showsControlBar && !controlBarFrame.isNull
                                         ? controlBarFrame.maxY : presentation.fullScreenTopInset ?? 0))
                .allowsHitTesting(false)
        }
    }

    /// Keyboard capture, the shortcuts to send, full screen and 「断开会话」, at the top of the picture while the pointer
    /// rests there (DKS-545). Clicks on it stay here, like on the other overlays; hidden, it is not in the window.
    @ViewBuilder private var controlBar: some View {
        if showsControlBar {
            SessionControlBarView(controller: controller, presentation: presentation)
                .background(controlRegion)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(sessionViewSpace)) } action: {
                    controlBarFrame = $0
                }
                .onDisappear { controlBarFrame = .null }
                .padding(.top, 8 + (presentation.fullScreenTopInset ?? 0))
                .padding(.horizontal, 8)
        }
    }

    @ViewBuilder private var sessionMessage: some View {
        if let screen = controller.sessionEndScreen {
            SessionEndOverlay(screen: screen, closeWindow: closeWindow) {
                Task { _ = try? await controller.reconnectEndedSession() }
            }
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
        } else if controller.state.active, let interruption = controller.hostCaptureInterruption {
            // Only the button takes clicks; the rest lets them through to the picture, as before.
            ContentUnavailableView {
                Label(interruption.title, systemImage: "exclamationmark.triangle")
                    .allowsHitTesting(false)
            } description: {
                Text(interruption.guidance)
                    .allowsHitTesting(false)
            } actions: {
                // How to keep an unattended Mac mini from locking again (DKS-543). Clicks on it stay here.
                if let prevention = interruption.prevention {
                    Button("如何避免自动锁屏") { showsLockPrevention = true }
                        .buttonStyle(.bordered)
                        .background(controlRegion)
                        .popover(isPresented: $showsLockPrevention) { CapturePreventionHelp(text: prevention) }
                }
            }
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { Color.black.opacity(0.62).allowsHitTesting(false) }
        } else if video.frameSize == nil || !controller.state.active {
            Text(controller.stateLabel)
                .foregroundStyle(.white)
                .allowsHitTesting(false)
        } else if let guidance = controller.hostInputPermissionGuidance {
            VStack(spacing: 6) {
                Label("键鼠操作暂不可用", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text(guidance)
                    .font(.callout)
            }
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(12)
            .frame(maxWidth: 360)
            .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 16)
            .allowsHitTesting(false)
        }
    }

    private var controlRegion: some View {
        SessionControlRegion(controls: localControls).allowsHitTesting(false)
    }

    /// A corner notice until ICE recovers, in a window as in full screen (DKS-545); the window title also says
    /// 「· 网络不稳定」.
    @ViewBuilder private var networkNotice: some View {
        if controller.state.active && controller.isNetworkUnstable {
            Label("网络不稳定", systemImage: "wifi.exclamationmark")
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.85), in: Capsule())
                .padding(12)
                .padding(.top, presentation.fullScreenTopInset ?? 0)
                .allowsHitTesting(false)
        }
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

/// What 「如何避免自动锁屏」 opens (DKS-543): the settings that keep an unattended Mac mini from locking.
struct CapturePreventionHelp: View {
    let text: String

    var body: some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 320, alignment: .leading)
            .padding(14)
    }
}

/// The session window once its session is over (DKS-543): on the dimmed picture, like 「正在重新连接」, what happened,
/// what to do next, and 「关闭窗口」 and 「重新连接」, the default button on the right.
private struct SessionEndOverlay: View {
    let screen: SessionEndScreen
    let closeWindow: () -> Void
    let reconnect: () -> Void
    /// Return presses the default button only after a moment: a Return the user was typing on the Mac mini as the
    /// session ended must not reconnect it.
    @State private var acceptsReturn = false
    static let returnDelay: Duration = .milliseconds(500)

    private func shortcut(for action: SessionEndScreen.Action) -> KeyboardShortcut? {
        acceptsReturn && screen.defaultAction == action ? .defaultAction : nil
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: screen.reconnect == nil ? "lock" : "xmark.circle")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(screen.title)
                .font(.title3.weight(.semibold))
            if let detail = screen.detail {
                Text(detail)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button("关闭窗口", action: closeWindow)
                    .keyboardShortcut(shortcut(for: .closeWindow))
                if let available = screen.reconnect {
                    Button("重新连接", action: reconnect)
                        .keyboardShortcut(shortcut(for: .reconnect))
                        .disabled(available == .unavailable)
                }
            }
            .controlSize(.large)
            .padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 440)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.62))
        // Light text and controls on the dark backdrop, in either appearance.
        .environment(\.colorScheme, .dark)
        .task {
            do { try await Task.sleep(for: Self.returnDelay) } catch { return }
            acceptsReturn = true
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
        hostingView.safeAreaRegions = []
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

/// The session's figures: the five the admin console also shows, and the rest after 「显示全部」 (DKS-545).
private struct SessionStatisticsOverlay: View {
    let controller: ControllerSessionEngine
    @Bindable var presentation: SessionPresentation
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
                HStack(spacing: 6) {
                    Button(presentation.showsAllStatistics ? "收起" : "显示全部") {
                        presentation.showsAllStatistics.toggle()
                    }
                    Button(copied ? "已复制诊断信息" : "复制诊断信息") {
                        guard let text = controller.sessionDiagnosticsText else { return }
                        Task { copied = await SystemClipboard.general.copyText(text) }
                    }
                }
                .controlSize(.small)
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
            metricRows(statistics.summaryFields)
            if presentation.showsAllStatistics {
                metricRows(statistics.otherConnectionFields(inputEchoRTT: controller.inputEchoRTT)
                    + [("画面优先", controller.videoPriority.title)])
                Divider().gridCellUnsizedAxes(.horizontal).gridCellColumns(2)
                Text("画面延迟")
                    .fontWeight(.semibold)
                    .accessibilityAddTraits(.isHeader)
                    .gridCellColumns(2)
                metricRows(statistics.videoLatencyFields)
            }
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

/// The control bar's buttons (DKS-545), each doing what its item in the 「会话」 menu does. A narrow window shows only
/// their icons.
private struct SessionControlBarView: View {
    let controller: ControllerSessionEngine
    let presentation: SessionPresentation

    var body: some View {
        ViewThatFits(in: .horizontal) {
            items.labelStyle(.titleAndIcon)
            items.labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .controlSize(.large)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(.separator) }
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
    }

    private var items: some View {
        HStack(spacing: 14) {
            Toggle(isOn: Binding(get: { controller.keyboardCaptureActive }, set: { _ in
                controller.activateSessionKeyboardControl { presentation.showsKeyboardPermissions.toggle() }
            })) {
                Label("键盘捕获", systemImage: controller.keyboardCaptureActive ? "keyboard.fill" : "keyboard")
            }
            .toggleStyle(.button)
            .disabled(controller.sessionKeyboardControl == .resetting)
            .help("键盘捕获（⌃⌥⌘⎋）")
            Menu {
                sessionShortcutItems(controller)
            } label: {
                Label {
                    Text(verbatim: Self.sendShortcuts)
                } icon: {
                    Image(nsImage: Self.sendShortcutsIcon)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!controller.canSendShortcuts)
            .help(Self.sendShortcuts)
            // With only the icon, in a narrow window, the pop-up button reported no name (DKS-590). With this label
            // it reports its icon's description, which is why the icon carries the name too; neither works alone.
            .accessibilityLabel(Self.sendShortcuts)
            let fullScreen = presentation.isFullScreen
            Button {
                presentation.perform(.fullScreen)
            } label: {
                Label(fullScreen ? "退出全屏" : "全屏",
                      systemImage: fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.plain)
            .help(fullScreen ? "退出全屏（⌃⌘F）" : "全屏（⌃⌘F）")
            Button {
                presentation.perform(.disconnect)
            } label: {
                Label("断开会话", systemImage: "xmark.circle")
            }
            .buttonStyle(.plain)
            .help("断开会话（⌃⌘X）")
        }
        .fixedSize()
    }

    private static let sendShortcuts = "发送快捷键"
    private static let sendShortcutsIcon = NSImage(systemSymbolName: "command", accessibilityDescription: sendShortcuts)
        ?? NSImage()
}

/// Whether keyboard capture forwards to the host, as a switch in the session window's popover, with its shortcut
/// below it (DKS-545).
struct SessionKeyboardForwardingToggle: View {
    let controller: ControllerSessionEngine

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Toggle("转发到主机", isOn: Binding(get: { controller.keyboardCaptureActive },
                                           set: { controller.setKeyboardCapture($0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!controller.keyboardCaptureAvailable)
                // The switch itself reports no name otherwise.
                .accessibilityLabel("转发到主机")
                .accessibilityHint("也可同时按下控制键、选项键、命令键和退出键切换键盘转发")
            Text("也可以按 ⌃⌥⌘⎋ 切换")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Reports where the pointer is in the session window, for the control bar (DKS-545): the location in the picture's
/// coordinates, y down, or nil once it left the window or the window is no longer key. It only watches: it takes no
/// click, and nothing it sees goes to the host.
struct SessionPointerTracker: NSViewRepresentable {
    let moved: (CGPoint?) -> Void

    func makeNSView(context: Context) -> PointerTracker { PointerTracker(moved: moved) }
    func updateNSView(_ view: PointerTracker, context: Context) { view.moved = moved }

    final class PointerTracker: NSView {
        var moved: (CGPoint?) -> Void

        init(moved: @escaping (CGPoint?) -> Void) {
            self.moved = moved
            super.init(frame: .zero)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved,
                                                                  .mouseEnteredAndExited],
                                           owner: self, userInfo: nil))
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func mouseMoved(with event: NSEvent) { moved(convert(event.locationInWindow, from: nil)) }
        override func mouseEntered(with event: NSEvent) { moved(convert(event.locationInWindow, from: nil)) }
        override func mouseExited(with event: NSEvent) { moved(nil) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }

        @objc private func windowResignedKey(_: Notification) { moved(nil) }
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
    let panMode: SessionPanMode
    let localControls: NSHashTable<NSView>
    let isApplicationActive: () -> Bool

    func makeNSView(context: Context) -> MouseSurface {
        MouseSurface(controller: controller, video: video, localControls: localControls, isApplicationActive: isApplicationActive)
    }
    func updateNSView(_ view: MouseSurface, context: Context) {
        view.updatePicture(cursor: frameAspectRatio == nil ? nil : cursor)
        view.allowsLocalPan = allowsLocalPan
        view.panMode = panMode
    }
    static func dismantleNSView(_ view: MouseSurface, coordinator: ()) { view.stop() }
}

final class MouseSurface: NSView {
    private let controller: ControllerSessionEngine
    private let input: SessionMouseInput
    private var frameLink: CADisplayLink?
    private var clickMonitor: Any?
    private var cursor: NSCursor?
    private let localControls: NSHashTable<NSView>
    private let isApplicationActive: () -> Bool
    var allowsLocalPan = false
    var panMode = SessionPanMode.atEdges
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
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                             .otherMouseDown, .otherMouseUp]
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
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
        guard let window, event.window === window, let action = ControllerMouseEvent(buttonEvent: event) else { return }
        let location = event.locationInWindow
        input.observeClick(action, at: convert(location, from: nil), in: bounds, focus: focus,
                           blocksForwarding: isOverLocalControl(at: location), visibleRect: visibleRect)
    }

    private func forwardButton(_ event: NSEvent) {
        if let action = ControllerMouseEvent(buttonEvent: event) { forward(action, event) }
    }

    // Pan first, so the host receives the pointer's position in the scrolled picture.
    override func mouseMoved(with event: NSEvent) {
        panPicture(following: event)
        forward(.move, event)
    }

    override func mouseDragged(with event: NSEvent) {
        panPicture(following: event)
        forward(.drag, event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        panPicture(following: event)
        forward(.drag, event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard MouseButton(otherButtonNumber: event.buttonNumber) != nil else { return }
        panPicture(following: event)
        forward(.drag, event)
    }

    /// Scrolls an original-size picture larger than the window as the pointer moves.
    private func panPicture(following event: NSEvent) {
        guard allowsLocalPan, focus == .focused, let scrollView = enclosingScrollView,
              let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let bounds = clip.bounds
        let content = document.frame.size
        let location = clip.convert(event.locationInWindow, from: nil)
        let flipped = clip.isFlipped
        // SessionPan works top-down; NSEvent reports downward movement as a positive deltaY.
        let pointer = CGPoint(x: location.x - bounds.minX, y: flipped ? location.y - bounds.minY : bounds.maxY - location.y)
        let origin = CGPoint(x: bounds.minX, y: flipped ? bounds.minY : content.height - bounds.maxY)
        let next = SessionPan.origin(for: panMode, pointer: pointer, movement: CGVector(dx: event.deltaX, dy: event.deltaY),
                                     current: origin, viewport: bounds.size, content: content)
        guard next != origin else { return }
        clip.scroll(to: CGPoint(x: next.x, y: flipped ? next.y : content.height - bounds.height - next.y))
        scrollView.reflectScrolledClipView(clip)
    }

    override func mouseDown(with event: NSEvent) { forwardButton(event) }
    override func mouseUp(with event: NSEvent) { forwardButton(event) }
    override func rightMouseDown(with event: NSEvent) { forwardButton(event) }
    override func rightMouseUp(with event: NSEvent) { forwardButton(event) }
    override func otherMouseDown(with event: NSEvent) { forwardButton(event) }
    override func otherMouseUp(with event: NSEvent) { forwardButton(event) }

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
