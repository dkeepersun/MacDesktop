import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

@main
struct ControllerApp: App {
    @NSApplicationDelegateAdaptor(ControllerAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
#if RELEASE_SMOKE
    @State private var accessKey = ""
#else
    @State private var accessKey = ControllerAccessKey.load()
#endif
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
#if RELEASE_SMOKE
                FileHandle.standardOutput.write(Data("控制端主窗口就绪\n".utf8))
#else
                controller.connect(to: ServerAddress.resolve(override: serverAddressOverride), accessKey: accessKey)
#endif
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
                    WebRTCVideoView(video: video)
                } permissions: {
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
#if RELEASE_SMOKE
        let fileTransfers: FileTransferConfiguration? = nil
#else
        let fileTransfers = FileTransferConfiguration(receivingFolder: LocalReceivingFolder.standard(for: .controller),
                                                       confirmLargeFiles: FileTransferConfirmation.ask)
#endif
        let controller = ControllerSessionEngine(
            name: identity.name, installationID: identity.id, makePeer: WebRTCSessionFactory(video: video).makePeer,
            keyboardCapturePreferred: defaults.bool(forKey: preferenceKey),
            saveKeyboardCapturePreference: { defaults.set($0, forKey: preferenceKey) },
            savedHostID: savedHostID, resumeHostID: requestedHostID,
            renderIntervalSeconds: { video.renderIntervalSeconds },
            diagnosticDebugLog: diagnostics.debugLog,
            clipboard: SystemClipboard.general,
            fileTransfers: fileTransfers,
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
