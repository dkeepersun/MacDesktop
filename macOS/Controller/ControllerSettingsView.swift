import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

enum ControllerSettingsPane: String, CaseIterable, Identifiable {
    case general, keyboardAndMouse, picture, filesAndClipboard, accountAndServer

    /// The pane the settings window shows, kept in the standard user defaults.
    static let storageKey = "controllerSettingsPane"

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "通用"
        case .keyboardAndMouse: "键盘与鼠标"
        case .picture: "画面"
        case .filesAndClipboard: "文件与剪贴板"
        case .accountAndServer: "账号与服务器"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .keyboardAndMouse: "keyboard"
        case .picture: "display"
        case .filesAndClipboard: "doc.on.clipboard"
        case .accountAndServer: "person.crop.circle"
        }
    }
}

struct ControllerSettingsView: View {
    let controller: ControllerSessionEngine
    @Bindable var preferences: ControllerPreferences
    let account: AccountServerSettings
    let toolbarDefaultChanged: (Bool) -> Void
    @AppStorage(ControllerSettingsPane.storageKey) private var selection = ControllerSettingsPane.general

    var body: some View {
        TabView(selection: $selection) {
            ForEach(ControllerSettingsPane.allCases) { pane in
                content(for: pane)
                    .tabItem { Label(pane.title, systemImage: pane.systemImage) }
                    .tag(pane)
            }
        }
        .frame(width: 560)
    }

    @ViewBuilder private func content(for pane: ControllerSettingsPane) -> some View {
        switch pane {
        case .general: GeneralSettingsPane(preferences: preferences, toolbarDefaultChanged: toolbarDefaultChanged)
        case .keyboardAndMouse: KeyboardMouseSettingsPane(controller: controller, preferences: preferences)
        case .picture: PictureSettingsPane(controller: controller, preferences: preferences)
        case .filesAndClipboard: FilesClipboardSettingsPane(controller: controller, preferences: preferences)
        case .accountAndServer: account
        }
    }
}

private struct GeneralSettingsPane: View {
    @Bindable var preferences: ControllerPreferences
    let toolbarDefaultChanged: (Bool) -> Void
    @AppStorage(SessionPresentation.toolbarDefaultKey) private var showsToolbarByDefault = true

    var body: some View {
        Form {
            Picker("全屏方式", selection: $preferences.fullScreenMode) {
                Text("使用独立空间（系统全屏）").tag(SessionFullScreenMode.separateSpace)
                Text("在当前空间铺满屏幕").tag(SessionFullScreenMode.currentSpace)
            }
            .pickerStyle(.radioGroup)
            Section("全屏时") {
                Toggle("隐藏程序坞", isOn: $preferences.fullScreenHidesDock)
                Toggle("隐藏菜单栏", isOn: $preferences.fullScreenHidesMenuBar)
                Toggle("显示工具栏把手", isOn: Binding(get: { showsToolbarByDefault }, set: { toolbarDefaultChanged($0) }))
                Text("隐藏菜单栏时，macOS 会同时隐藏程序坞。按 ⌃⌘F 退出全屏，⌃⌘T 显示或隐藏工具栏把手。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("会话") {
                Toggle("网络中断后自动重连", isOn: $preferences.session.reconnectsAutomatically)
                Toggle("会话进行中阻止本机显示器睡眠", isOn: $preferences.session.preventsDisplaySleep)
                Toggle("会话窗口最小化或被完全遮挡时暂停画面更新", isOn: $preferences.session.pausesHiddenVideo)
                Toggle("记住会话窗口的位置和大小", isOn: $preferences.remembersSessionWindowFrame)
            }
        }
        .formStyle(.grouped)
    }
}

private struct KeyboardMouseSettingsPane: View {
    let controller: ControllerSessionEngine
    @Bindable var preferences: ControllerPreferences

    var body: some View {
        Form {
            Section("键盘") {
                Toggle("会话开始后自动捕获键盘", isOn: Binding(get: { controller.automaticKeyboardCapture },
                                                    set: controller.setAutomaticKeyboardCapture))
                Toggle("把系统快捷键发给主机", isOn: $preferences.session.sendsSystemShortcuts)
                Text("包括 \(SessionShortcut.systemShortcutLabels)。关闭后这些快捷键留在本机。按 ⌃⌥⌘⎋ 随时释放或恢复键盘捕获。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                KeyRemapTable(remaps: $preferences.session.keyRemaps)
            } header: {
                Text("按键映射")
            } footer: {
                Text("把本机按下的组合键换成另一个组合键发给主机。Mac 到 Mac 通常不需要映射。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("滚动") {
                Picker("方向", selection: $preferences.session.scrollDirection) {
                    Text("跟随本机设置").tag(SessionScrollDirection.followsSystem)
                    Text("反向").tag(SessionScrollDirection.reversed)
                }
                LabeledContent("速度") {
                    HStack {
                        Slider(value: $preferences.session.scrollSpeed,
                               in: ControllerSessionSettings.scrollSpeedRange, step: 0.25)
                        Text(verbatim: preferences.session.scrollSpeed.formatted(.number.precision(.fractionLength(2))) + "×")
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct KeyRemapTable: View {
    @Binding var remaps: [KeyRemap]

    var body: some View {
        if remaps.isEmpty {
            Text("没有映射").foregroundStyle(.secondary)
        }
        ForEach($remaps) { $remap in
            HStack(spacing: 8) {
                Toggle("启用", isOn: $remap.isEnabled)
                    .labelsHidden()
                    .help(remap.isEnabled ? "停用这一行" : "启用这一行")
                KeyChordEditor(title: "本机按键", chord: $remap.local)
                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                KeyChordEditor(title: "发给主机的按键", chord: $remap.remote)
                Spacer(minLength: 0)
                Button {
                    remaps.removeAll { $0.id == remap.id }
                } label: {
                    Label("删除", systemImage: "minus.circle")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("删除这一行")
            }
            .opacity(remap.isEnabled ? 1 : 0.55)
        }
        HStack {
            Button("添加映射") {
                remaps.append(KeyRemap(local: KeyChord(.option, "ArrowLeft"), remote: KeyChord(.command, "ArrowLeft")))
            }
            Button("恢复默认") { remaps = [] }
                .disabled(remaps.isEmpty)
        }
    }
}

private struct KeyChordEditor: View {
    let title: String
    @Binding var chord: KeyChord

    var body: some View {
        HStack(spacing: 2) {
            ForEach(KeyChord.Modifiers.ordered, id: \.symbol) { entry in
                Toggle(entry.symbol, isOn: Binding(
                    get: { chord.modifiers.contains(entry.modifier) },
                    set: { isOn in
                        if isOn { chord.modifiers.insert(entry.modifier) } else { chord.modifiers.remove(entry.modifier) }
                    }
                ))
                .toggleStyle(.button)
                .controlSize(.small)
            }
            Picker(title, selection: $chord.key) {
                ForEach(KeyChord.selectableKeys, id: \.self) { key in
                    Text(verbatim: KeyChord.keyLabel(key)).tag(key)
                }
            }
            .labelsHidden()
            .frame(width: 78)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title)：\(chord.label)")
    }
}

private struct PictureSettingsPane: View {
    let controller: ControllerSessionEngine
    @Bindable var preferences: ControllerPreferences

    var body: some View {
        Form {
            Section("缩放") {
                Picker("画面缩放默认值", selection: $preferences.defaultZoom) {
                    ForEach(SessionZoom.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("原始大小时画面随指针移动", selection: $preferences.originalSizePan) {
                    Text("持续跟随").tag(SessionPanMode.followsPointer)
                    Text("指针碰到边缘才移动").tag(SessionPanMode.atEdges)
                }
                Text("画面比窗口大时生效，也可以按住 ⌥ 用两指滚动平移。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("全屏") {
                Toggle("全屏时让主机分辨率匹配本机屏幕", isOn: $preferences.session.matchesHostResolutionInFullScreen)
                Text("进入全屏后，主机的共享显示器临时换成和本机屏幕宽高比相同的模式，画面铺满不留黑边。"
                     + "共享显示器本身的分辨率会跟着变，退出全屏或会话结束时恢复。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("画面优先") {
                Picker("网络变差时", selection: Binding(get: { controller.videoPriority }, set: controller.setVideoPriority)) {
                    ForEach(SessionVideoPriority.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text(controller.videoPriority == .quality
                     ? "保持分辨率，先降低帧率，适合看文字。"
                     : "保持帧率，先降低分辨率，适合拖动窗口和看动画。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("会话中切换立即生效，也可以在菜单栏「会话」菜单里切换。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("工具栏") {
                Toggle("显示连接质量点", isOn: $preferences.showsConnectionQuality)
            }
        }
        .formStyle(.grouped)
    }
}

private struct FilesClipboardSettingsPane: View {
    let controller: ControllerSessionEngine
    @Bindable var preferences: ControllerPreferences

    private static let thresholds: [Int] = [100, 500, 1024, 2048, 5120, 10240].map { $0 * 1024 * 1024 }

    var body: some View {
        Form {
            Section("剪贴板") {
                Toggle("剪贴板同步", isOn: Binding(get: { controller.clipboardSyncEnabled },
                                                 set: controller.setClipboardSyncEnabled))
            }
            Section {
                LabeledContent("接收文件夹") {
                    HStack {
                        Text(verbatim: folder.path(percentEncoded: false))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.path(percentEncoded: false))
                        Button("选择…", action: chooseFolder)
                        Button("恢复默认") { preferences.receivingFolder = nil }
                            .disabled(preferences.receivingFolder == nil)
                    }
                }
                Picker("超过多大时先确认", selection: $preferences.largeFileConfirmationBytes) {
                    ForEach(thresholdChoices, id: \.self) { bytes in
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)).tag(bytes)
                    }
                }
            } header: {
                Text("文件传输")
            } footer: {
                Text("发送超过这个大小的文件前先询问。修改从下一次会话开始生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var folder: URL {
        preferences.receivingFolder ?? LocalReceivingFolder.standard(for: .controller).directory
    }

    private var thresholdChoices: [Int] {
        let current = preferences.largeFileConfirmationBytes
        return Self.thresholds.contains(current) ? Self.thresholds : (Self.thresholds + [current]).sorted()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        preferences.receivingFolder = url
    }
}

/// What the controller says about signing in and out, shared by the main window and the settings.
enum ControllerAccountText {
    static let signInEffect = "登录后，控制端只看到同一账号下的主机，看不到用访问密钥连接的主机。以后要改回访问密钥，需要管理员在管理台移除这台控制端。"
    static let signOutNote = "退出登录后控制端会断开，不会自动改用访问密钥。要改用访问密钥，请管理员先在管理台移除这台控制端，然后在设置里保存访问密钥。"

    static func notice(_ notice: ControllerSignInNotice?) -> String? {
        switch notice {
        case .usingAccessKey: "现在用访问密钥连接 Go 服务，可以先不登录。"
        case .offline: "控制端现在离线，登录后自动连接。"
        case .accountRequired:
            "这台控制端之前登录过账号，Go 服务不再接受它的访问密钥。请重新登录；要改用访问密钥，请管理员先在管理台移除这台控制端，然后在设置里保存访问密钥。"
        case nil: nil
        }
    }

    static let signInEndsSession = "登录后控制端用账号重新连接 Go 服务，正在进行的会话会结束。"

    /// Asks before signing out, since signing out ends the current session.
    @MainActor static func signOut(_ controller: ControllerSessionEngine) {
        let alert = NSAlert()
        alert.messageText = "退出登录？"
        alert.informativeText = "会结束当前会话。" + signOutNote
        alert.addButton(withTitle: "退出登录")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await controller.signOut() }
    }
}

struct AccountServerSettings: View {
    @State var name: String
    @State var accessKey: String
    @State var serverAddress: String
    @State private var saveSucceeded: Bool? = nil
    @State private var testResult: Result<Void, any Error>? = nil
    @State private var testTask: Task<Void, Never>? = nil
    @State private var showsSignIn = false
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    let save: (String, String, String) -> Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section("账号") {
                if let signedIn = account.credential {
                    LabeledContent("当前账号") {
                        HStack {
                            Text(verbatim: signedIn.email)
                            Button("退出登录") { ControllerAccountText.signOut(controller) }
                        }
                    }
                    Text(ControllerAccountText.signOutNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("当前账号") {
                        HStack {
                            Text("未登录")
                            Button("登录或注册…") { showsSignIn = true }
                        }
                    }
                    if let notice = ControllerAccountText.notice(controller.signInNotice) {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(controller.signInNotice == .usingAccessKey ? Color.secondary : .red)
                    }
                    Text(ControllerAccountText.signInEffect)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Go 服务") {
                TextField("控制端名称", text: $name)
                SecureField("访问密钥", text: $accessKey)
                if let error = controller.accessKeyError {
                    Text("当前连接：\(error)").foregroundStyle(.red)
                }
                if account.credential != nil {
                    Text("已登录账号，连接 Go 服务时不使用访问密钥。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Go 服务地址") {
                    HStack(spacing: 8) {
                        TextField("Go 服务地址", text: $serverAddress, prompt: Text(ServerAddress.builtIn))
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
                        saveSucceeded = save(trimmedName, accessKey,
                                             serverAddress.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    .disabled(trimmedName.isEmpty)
                    if let saveSucceeded {
                        Text(saveSucceeded ? "已保存" : "无法保存访问密钥。")
                            .foregroundStyle(saveSucceeded ? Color.secondary : .red)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsSignIn) {
            VStack(alignment: .leading, spacing: 8) {
                Text("登录账号").font(.headline)
                Text(ControllerAccountText.signInEffect)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if controller.state.active {
                    Text(ControllerAccountText.signInEndsSession)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                AccountSignInForm(account)
                    .frame(minHeight: 240)
                HStack {
                    Spacer()
                    Button("取消") { showsSignIn = false }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding()
            .frame(width: 440)
        }
        .onChange(of: account.credential != nil) { _, signedIn in
            if signedIn { showsSignIn = false }
        }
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
