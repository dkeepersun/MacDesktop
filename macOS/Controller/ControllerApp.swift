import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @NSApplicationDelegateAdaptor(ControllerAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var accessKey = ControllerAccessKey.load()
    @State private var serverAddressOverride = ServerAddress.override()
    @State private var showsPermissions = false

    private var controller: ControllerSessionEngine { appDelegate.controller }
    private var video: WebRTCVideo { appDelegate.video }

    var body: some Scene {
        Group {
            mainWindow
            sessionWindow
            settings
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("导出诊断信息…", action: exportDiagnostics)
            }
            CommandGroup(after: .help) {
                Button("导出诊断信息…", action: exportDiagnostics)
            }
        }
    }

    private var mainWindow: some Scene {
        Window("控制端", id: "controller") {
            VStack(spacing: 0) {
                serverStatusRow
                Divider()
                permissionPanel
                Divider()
                hostCards
                if case .disconnected = controller.state {
                    Divider()
                    Text(controller.state.label)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(10)
                }
            }
            .frame(minWidth: 360, minHeight: 300)
            .onAppear {
                controller.connect(to: ServerAddress.resolve(override: serverAddressOverride), accessKey: accessKey)
            }
        }
        .defaultSize(width: 660, height: 400)
        .windowResizability(.contentMinSize)
        .onChange(of: controller.hasRestoredSessionWindowRequest) {
            if !appDelegate.isTerminating, controller.takeRestoredSessionWindowRequest() {
                openWindow(id: "session")
            }
        }
    }

    private var sessionWindow: some Scene {
        Window("会话", id: "session") {
            SessionFileDropView(controller: controller) {
                SessionView(controller: controller, video: video) {
                    permissionRows(inSessionToolbar: true)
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
            .frame(minWidth: 320, minHeight: 180)
            .windowFullScreenBehavior(.enabled)
            .onChange(of: controller.state) { previous, current in
                if previous == .reconnecting, !current.active, !appDelegate.isTerminating,
                   let window = appDelegate.sessionWindow {
                    openWindow(id: "controller")
                    window.close()
                }
            }
            .background(SessionWindowReference { appDelegate.sessionWindow = $0 }.allowsHitTesting(false))
        }
        .defaultSize(width: 960, height: 540)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }

    private var settings: some Scene {
        Settings {
            ControllerSettings(
                name: controller.name, accessKey: accessKey, serverAddress: serverAddressOverride, controller: controller
            ) { name, newAccessKey, newAddress in
                if !accessKey.utf8.elementsEqual(newAccessKey.utf8) {
                    guard ControllerAccessKey.save(newAccessKey) else { return false }
                    accessKey = newAccessKey
                }
                UserDefaults.standard.set(name, forKey: "controllerName")
                ServerAddress.saveOverride(newAddress, replacing: serverAddressOverride)
                controller.name = name
                serverAddressOverride = newAddress
                controller.connect(to: ServerAddress.resolve(override: newAddress), accessKey: newAccessKey,
                                   retryRejectedAccessKey: true)
                return true
            }
        }
    }

    private func exportDiagnostics() {
        guard !appDelegate.isTerminating else { return }
        let accessibility: PermissionStatus = controller.accessibilityGranted ? .enabled : .disabled
        appDelegate.diagnostics.exportToDesktop(
            sessionStatistics: controller.sessionDiagnosticsText,
            permissions: [
                "辅助功能：\(accessibility.label)",
                "键盘捕获：\(controller.keyboardCaptureStatus.label)",
            ],
            serverAddress: ServerAddress.resolve(override: serverAddressOverride), accessKey: accessKey
        )
    }

    private var serverStatusRow: some View {
        let (color, message) = switch controller.serverStatus {
        case let .connected(host): (Color.green, "已连接 \(host)")
        case .reconnecting: (Color.yellow, "正在重新连接…")
        case let .failed(reason): (Color.red, "连不上：\(reason.localizedDescription)")
        }
        return HStack(spacing: 8) {
            statusDot(color)
            Text(message)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .help(message)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private var hasPermissionIssue: Bool {
        !controller.accessibilityGranted || controller.keyboardCaptureStatus == .captureFailed
    }

    private var permissionPanel: some View {
        DisclosureGroup(isExpanded: $showsPermissions) {
            permissionRows(inSessionToolbar: false)
                .padding(.vertical, 8)
        } label: {
            HStack(spacing: 8) {
                statusDot(hasPermissionIssue ? .red : .green)
                Text(hasPermissionIssue ? "权限需要处理" : "权限正常")
                    .font(.callout)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .onChange(of: hasPermissionIssue, initial: true) { _, hasIssue in showsPermissions = hasIssue }
    }

    private var hostCards: some View {
        Group {
            if controller.hosts.isEmpty {
                ContentUnavailableView {
                    Label("暂无主机", systemImage: "desktopcomputer")
                } description: {
                    Text("主机连接到同一 Go 服务后会出现在这里。")
                } actions: {
                    SettingsLink { Text("打开设置") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 60)) { timeline in
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 12)], spacing: 12) {
                            ForEach(controller.hosts, id: \.installationID) { host in
                                hostCard(host, at: timeline.date)
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func hostCard(_ host: Device, at date: Date) -> some View {
        let activity = controller.hostActivity(for: host)
        let serverReady = switch controller.serverStatus {
        case .connected: true
        case .reconnecting, .failed: false
        }
        return HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(host.online ? Color.accentColor : .secondary)
                .frame(width: 36, height: 36)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(host.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .help(host.name)
                HStack(spacing: 6) {
                    statusDot(host.online ? .green : .gray)
                    Text(activity.statusLabel(online: host.online, at: date))
                }
                if let lastConnected = activity.lastConnected {
                    Text("上次连接 \(lastConnected.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("尚未连接")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("连接") {
                Task {
                    if (try? await controller.requestSession(with: host)) == true {
                        openWindow(id: "session")
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!serverReady || !host.online || controller.state == .reconnecting ||
                      (controller.state.active && controller.sessionHostID != host.installationID))
            .accessibilityLabel("连接 \(host.name)")
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary)
                .allowsHitTesting(false)
        }
    }

    private func statusDot(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }

    private func permissionRows(inSessionToolbar: Bool) -> some View {
        let forwardingLabel = controller.keyboardCaptureActive ? "转发中" : "转发已关闭"
        let captureStatus = controller.keyboardCaptureStatus
        let permissionStatus = !inSessionToolbar && captureStatus == .disabled ? .sessionOnly : captureStatus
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
            PermissionRow("键盘截获", status: permissionStatus) {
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
}

private struct SessionView<Permissions: View>: View {
    let controller: ControllerSessionEngine
    let video: WebRTCVideo
    @ViewBuilder let permissions: () -> Permissions

    private enum Zoom: String, CaseIterable {
        case fit = "适应窗口"
        case original = "原始大小"
    }

    private static var revealHeight: CGFloat { 8 }
    private static var hideDelay: Duration { .seconds(2) }

    @Environment(\.displayScale) private var displayScale
    @State private var localControls = NSHashTable<NSView>.weakObjects()
    @State private var zoom = Zoom.fit
    @State private var pointerAtTop = false
    @State private var pointerOverToolbar = false
    @State private var toolbarVisible = false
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
            WebRTCVideoView(video: video)
                .frame(width: size.width, height: size.height)
                .overlay {
                    SessionMouseView(
                        controller: controller, video: video, cursor: controller.videoCursor,
                        frameAspectRatio: video.frameAspectRatio, allowsLocalPan: allowsLocalPan, localControls: localControls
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
                    ForEach(Zoom.allCases, id: \.self) { mode in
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
        let (color, quality) = switch controller.sessionStatistics?.connectionQuality {
        case .good: (Color.green, "良好")
        case .fair: (Color.yellow, "一般")
        case .poor: (Color.red, "较差")
        case nil: (Color.yellow, "等待统计")
        }
        return VStack(alignment: .trailing, spacing: 8) {
            Button { showsStatistics.toggle() } label: {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .frame(width: 24, height: 24)
                    .background(.regularMaterial, in: Circle())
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

@MainActor
private final class ControllerAppDelegate: NSObject, NSApplicationDelegate {
    private static let resumeHostArgument = "--resume-host"
    private static let resumeHostKey = "resumeHostAfterLastWindowClosed"
    let controller: ControllerSessionEngine
    let video: WebRTCVideo
    let diagnostics: DiagnosticExporter
    weak var sessionWindow: NSWindow?
    private enum Termination { case running, closingLastWindow, quitting, ready }
    private var termination = Termination.running
    var isTerminating: Bool { termination != .running }

    override init() {
        let video = WebRTCVideo()
        let diagnostics = DiagnosticExporter(role: .controller)
        self.video = video
        self.diagnostics = diagnostics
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
            diagnosticDebugLog: diagnostics.debugLog,
            clipboard: SystemClipboard.general,
            fileTransfers: FileTransferConfiguration(receivingFolder: LocalReceivingFolder.standard(for: .controller),
                                                     confirmLargeFiles: FileTransferConfirmation.ask),
            clipboardSyncEnabled: defaults.bool(forKey: clipboardPreferenceKey),
            saveClipboardSyncPreference: { defaults.set($0, forKey: clipboardPreferenceKey) },
            hostHistoryDefaults: defaults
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        diagnostics.startCheckpointing { [weak self] in
            guard let self else { return nil }
            return (controller.sessionDiagnosticsText, controller.accessKey)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard !isTerminating else { return false }
        termination = .closingLastWindow
        diagnostics.startClosing()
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
        diagnostics.startClosing()
        Task {
            await prepareToTerminate(afterLastWindowClosed: false)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func prepareToTerminate(afterLastWindowClosed: Bool) async {
        let hostID = await controller.shutdown(afterLastWindowClosed: afterLastWindowClosed)
        UserDefaults.standard.set(hostID, forKey: Self.resumeHostKey)
        await diagnostics.finishPendingWork(
            sessionStatistics: controller.sessionDiagnosticsText, accessKey: controller.accessKey
        )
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
                    guard let text = controller.sessionDiagnosticsText else { return }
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

    func makeNSView(context: Context) -> MouseSurface {
        MouseSurface(controller: controller, video: video, localControls: localControls)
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
    private var cursor: NSCursor?
    private let localControls: NSHashTable<NSView>
    var allowsLocalPan = false
    private var focus: SessionMouseInput.Focus {
        guard window?.isKeyWindow == true else { return .windowNotKey }
        return NSApp.isActive ? .focused : .applicationInactive
    }

    override var isFlipped: Bool { true }

    init(controller: ControllerSessionEngine, video: WebRTCVideo, localControls: NSHashTable<NSView>) {
        self.controller = controller
        self.localControls = localControls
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
        let location = event.locationInWindow
        let position = convert(location, from: nil)
        let blocked = blocksForwarding(at: position, locationInWindow: location)
        if case .move = action, focus == .focused {
            (blocked ? NSCursor.arrow : cursor ?? .arrow).set()
        }
        input.forward(action, at: position, in: bounds, focus: focus, blocksForwarding: blocked)
    }

    private func blocksForwarding(at position: CGPoint, locationInWindow: CGPoint) -> Bool {
        // AppKit tracking areas also report moves beneath SwiftUI overlays.
        !visibleRect.contains(position) || localControls.allObjects.contains { control in
            control.window === window && control.visibleRect.contains(control.convert(locationInWindow, from: nil))
        }
    }

    override func mouseMoved(with event: NSEvent) { forward(.move, event) }
    override func mouseDragged(with event: NSEvent) { forward(.drag, event) }
    override func rightMouseDragged(with event: NSEvent) { forward(.drag, event) }
    override func mouseDown(with event: NSEvent) { forward(.down(.left, event.clickCount), event) }
    override func mouseUp(with event: NSEvent) { forward(.up(.left, event.clickCount), event) }
    override func rightMouseDown(with event: NSEvent) { forward(.down(.right, event.clickCount), event) }
    override func rightMouseUp(with event: NSEvent) { forward(.up(.right, event.clickCount), event) }

    override func scrollWheel(with event: NSEvent) {
        let location = event.locationInWindow
        let position = convert(location, from: nil)
        input.scrollWheel(event, at: position, in: bounds, focus: focus,
                          blocksForwarding: blocksForwarding(at: position, locationInWindow: location),
                          allowsLocalPan: allowsLocalPan) {
            super.scrollWheel(with: $0)
        }
    }
}

private struct ControllerSettings: View {
    @State var name: String
    @State var accessKey: String
    @State var serverAddress: String
    @State private var saveSucceeded: Bool? = nil
    @State private var testResult: Result<Void, any Error>? = nil
    @State private var testTask: Task<Void, Never>? = nil
    let controller: ControllerSessionEngine
    let save: (String, String, String) -> Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            TextField("控制端名称", text: $name)
            SecureField("访问密钥", text: $accessKey)
            if let error = controller.accessKeyError {
                Text("当前连接：\(error)").foregroundStyle(.red)
            }
            LabeledContent("服务器地址") {
                HStack(spacing: 8) {
                    TextField("服务器地址", text: $serverAddress, prompt: Text(ServerAddress.builtIn))
                        .labelsHidden()
                    Button("测试连接", action: testConnection)
                        .disabled(trimmedName.isEmpty || testTask != nil)
                }
            }
            if testTask != nil {
                ProgressView("正在测试…").controlSize(.small)
            } else if let testResult {
                switch testResult {
                case .success:
                    Text("连接成功").foregroundStyle(.green)
                case let .failure(error):
                    Text("测试失败：\(error.localizedDescription)").foregroundStyle(.red)
                }
            }
            HStack {
                Button("保存") {
                    saveSucceeded = save(trimmedName, accessKey, serverAddress.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .disabled(trimmedName.isEmpty)
                if let saveSucceeded {
                    Text(saveSucceeded ? "已保存" : "无法保存访问密钥。")
                        .foregroundStyle(saveSucceeded ? Color.secondary : .red)
                }
            }
        }
        .padding()
        .frame(width: 490)
        .onChange(of: name) { clearFeedback() }
        .onChange(of: Array(accessKey.utf8)) { clearFeedback() }
        .onChange(of: serverAddress) { clearFeedback() }
        .onDisappear { clearFeedback() }
    }

    private func testConnection() {
        let address = ServerAddress.resolve(override: serverAddress)
        let name = trimmedName
        let key = accessKey
        testResult = nil
        testTask = Task {
            let result: Result<Void, any Error>
            do {
                try await controller.testConnection(to: address, name: name, accessKey: key)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            testResult = result
            testTask = nil
        }
    }

    private func clearFeedback() {
        testTask?.cancel()
        testTask = nil
        testResult = nil
        saveSucceeded = nil
    }
}
