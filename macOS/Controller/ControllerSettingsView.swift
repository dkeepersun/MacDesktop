import AppKit
import ControllerCore
import RemoteCore
import SwiftUI
import UniformTypeIdentifiers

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
        case .accountAndServer: "账号与 Go 服务"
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
    /// Saves a new controller name; 「通用」 calls it when the name is committed (Return, leaving the field or closing
    /// the window), not while it is typed (DKS-546).
    let rename: (String) -> Void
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
        case .general: GeneralSettingsPane(controller: controller, preferences: preferences, rename: rename)
        case .keyboardAndMouse: KeyboardMouseSettingsPane(controller: controller, preferences: preferences)
        case .picture: PictureSettingsPane(controller: controller, preferences: preferences)
        case .filesAndClipboard: FilesClipboardSettingsPane(controller: controller, preferences: preferences)
        case .accountAndServer: account
        }
    }
}

struct GeneralSettingsPane: View {
    let controller: ControllerSessionEngine
    @Bindable var preferences: ControllerPreferences
    let rename: (String) -> Void

    /// Under 「全屏」 (DKS-592). Both modes auto-hide the menu bar unless it is hidden; only system full screen slides
    /// out the title bar with it, since filling the current Space hides the title bar (`SessionWindow`).
    static let fullScreenNotes = [
        "隐藏菜单栏时，macOS 会同时隐藏程序坞。",
        "按 ⌃⌘F 退出全屏。",
        "使用系统全屏、没隐藏菜单栏时，把指针移到屏幕顶部会出现标题栏和红黄绿三个按钮。",
        "在当前空间铺满屏幕时不显示标题栏和这三个按钮。",
    ]

    var body: some View {
        Form {
            // The name moved here from 「账号与 Go 服务」(DKS-546).
            Section {
                ControllerNameField(name: controller.name, rename: rename)
            } header: {
                Text("这台 Mac")
            } footer: {
                Text(ControllerNameField.note)
                    .noteStyle()
            }
            // 「全屏方式」 and 「全屏时」 are one group (DKS-546).
            Section("全屏") {
                Picker("全屏方式", selection: $preferences.fullScreenMode) {
                    Text("使用独立空间（系统全屏）").tag(SessionFullScreenMode.separateSpace)
                    Text("在当前空间铺满屏幕").tag(SessionFullScreenMode.currentSpace)
                }
                .pickerStyle(.radioGroup)
                Toggle("全屏时隐藏程序坞", isOn: $preferences.fullScreenHidesDock)
                Toggle("全屏时隐藏菜单栏", isOn: $preferences.fullScreenHidesMenuBar)
                // Short sentences on lines of their own (DKS-548 I1).
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Self.fullScreenNotes, id: \.self) { Text($0) }
                }
                .noteStyle()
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

/// The controller name, without a 「保存」 button (DKS-546). It saves when editing ends: Return, the field losing the
/// focus, or the pane going away with the settings window. Typing alone saves nothing, so a key typed into the name
/// the window selected on opening changes nothing until then; Esc puts the saved name back. An empty name is not saved.
struct ControllerNameField: View {
    let name: String
    let rename: (String) -> Void
    @State private var draft: String
    @FocusState private var isFocused: Bool

    static let note = "主机和管理台显示的就是这个名字。按回车或离开输入框时保存，下次连接 Go 服务时生效。"

    init(name: String, rename: @escaping (String) -> Void) {
        self.name = name
        self.rename = rename
        _draft = State(initialValue: name)
    }

    var body: some View {
        TextField("控制端名称", text: $draft)
            .focused($isFocused)
            .onSubmit(commit)
            .onChange(of: isFocused) { if !isFocused { commit() } }
            .onDisappear(perform: commit)
            .onExitCommand { draft = name }
    }

    /// What committing `typed` saves: the trimmed name, unless it is empty or already the saved one.
    static func nameToSave(_ typed: String, saved: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == saved ? nil : trimmed
    }

    /// Saves the draft, then shows what is saved: an emptied field gets the name back, spaces go.
    private func commit() {
        let saved = Self.nameToSave(draft, saved: name)
        if let saved { rename(saved) }
        let shown = saved ?? name
        if draft != shown { draft = shown }
    }
}

struct KeyboardMouseSettingsPane: View {
    let controller: ControllerSessionEngine
    @Bindable var preferences: ControllerPreferences

    var body: some View {
        Form {
            Section("键盘") {
                Toggle("会话开始后自动捕获键盘", isOn: Binding(get: { controller.automaticKeyboardCapture },
                                                    set: controller.setAutomaticKeyboardCapture))
                Toggle("把系统快捷键发给主机", isOn: $preferences.session.sendsSystemShortcuts)
                Text("包括 \(SessionShortcut.systemShortcutLabels)。关闭后这些快捷键留在本机。按 ⌃⌥⌘⎋ 随时释放或恢复键盘捕获。")
                    .noteStyle()
            }
            Section {
                KeyRemapTable(remaps: $preferences.session.keyRemaps)
            } header: {
                Text("按键映射")
            } footer: {
                Text("把本机按下的组合键换成另一个组合键发给主机。Mac 到 Mac 通常不需要映射。")
                    .noteStyle()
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
                            .foregroundStyle(Color.noteText)
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// The key mapping as a table (DKS-546): 启用, 本机按键, 发给主机, 删除, with 「+」「−」 under it. 「−」 removes the
/// selected rows; each row's own button removes that row.
private struct KeyRemapTable: View {
    @Binding var remaps: [KeyRemap]
    @State private var selection = Set<KeyRemap.ID>()

    /// Room for the header and four rows; more rows scroll.
    static let height: CGFloat = 156

    var body: some View {
        VStack(spacing: 0) {
            Table($remaps, selection: $selection) {
                TableColumn("启用") { $remap in
                    Toggle("启用", isOn: $remap.isEnabled)
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .help(remap.isEnabled ? "停用这一行" : "启用这一行")
                }
                .width(36)
                TableColumn("本机按键") { $remap in
                    KeyChordEditor(title: "本机按键", chord: $remap.local)
                        .opacity(remap.isEnabled ? 1 : 0.55)
                }
                .width(min: 176, ideal: 180)
                TableColumn("发给主机") { $remap in
                    KeyChordEditor(title: "发给主机的按键", chord: $remap.remote)
                        .opacity(remap.isEnabled ? 1 : 0.55)
                }
                .width(min: 176, ideal: 180)
                TableColumn("删除") { $remap in
                    let id = remap.id
                    Button {
                        remaps.removeAll { $0.id == id }
                        selection.remove(id)
                    } label: {
                        Label("删除这一行", systemImage: "minus.circle")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("删除这一行")
                }
                .width(36)
            }
            .tableStyle(.bordered(alternatesRowBackgrounds: true))
            .overlay {
                if remaps.isEmpty {
                    Text("没有映射").foregroundStyle(Color.noteText)
                }
            }
            .frame(height: Self.height)
            HStack(spacing: 0) {
                Button(action: add) {
                    Image(systemName: "plus").frame(width: 22, height: 18)
                }
                .help("添加映射")
                .accessibilityLabel("添加映射")
                Divider().frame(height: 16)
                Button(action: removeSelected) {
                    Image(systemName: "minus").frame(width: 22, height: 18)
                }
                .disabled(!remaps.contains { selection.contains($0.id) })
                .help("删除选中的映射")
                .accessibilityLabel("删除选中的映射")
                Spacer()
                // No mappings is the default.
                Button("恢复默认") {
                    remaps = []
                    selection = []
                }
                .buttonStyle(.automatic)
                .disabled(remaps.isEmpty)
                .controlSize(.small)
            }
            .buttonStyle(.borderless)
            .padding(.top, 6)
        }
    }

    /// A row at the end, ⌥← sent as ⌘← like 「添加映射」 before DKS-546, selected so 「−」 removes it again.
    private func add() {
        let row = KeyRemap(local: KeyChord(.option, "ArrowLeft"), remote: KeyChord(.command, "ArrowLeft"))
        remaps.append(row)
        selection = [row.id]
    }

    private func removeSelected() {
        remaps.removeAll { selection.contains($0.id) }
        selection = []
    }
}

private struct KeyChordEditor: View {
    private static let modifierNames: [KeyChord.Modifiers: String] = [
        .control: "Control", .option: "Option", .shift: "Shift", .command: "Command",
    ]

    let title: String
    @Binding var chord: KeyChord

    var body: some View {
        HStack(spacing: 2) {
            ForEach(KeyChord.Modifiers.ordered, id: \.symbol) { entry in
                // Bordered also in a table, whose cells make buttons borderless.
                Toggle(entry.symbol, isOn: Binding(
                    get: { chord.modifiers.contains(entry.modifier) },
                    set: { isOn in
                        if isOn { chord.modifiers.insert(entry.modifier) } else { chord.modifiers.remove(entry.modifier) }
                    }
                ))
                .toggleStyle(.button)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text(verbatim: Self.modifierNames[entry.modifier] ?? entry.symbol))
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

struct PictureSettingsPane: View {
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
                    .noteStyle()
            }
            Section("全屏") {
                Toggle("全屏时让主机分辨率匹配本机屏幕", isOn: $preferences.session.matchesHostResolutionInFullScreen)
                VStack(alignment: .leading, spacing: 4) {
                    Text("进入全屏后，主机的共享显示器临时换成和本机屏幕宽高比相同的模式，画面铺满不留黑边。")
                    Text("共享显示器的分辨率会跟着变，退出全屏或会话结束时恢复。")
                }
                .noteStyle()
            }
            Section("画面优先") {
                Picker("网络变差时", selection: Binding(get: { controller.videoPriority }, set: controller.setVideoPriority)) {
                    ForEach(SessionVideoPriority.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.radioGroup)
                Text(controller.videoPriority == .quality
                     ? "保持分辨率，先降低帧率，适合看文字。"
                     : "保持帧率，先降低分辨率，适合拖动窗口和看动画。")
                    .noteStyle()
                Text("会话中切换立即生效，也可以在菜单栏「会话」菜单里切换。")
                    .noteStyle()
            }
        }
        .formStyle(.grouped)
    }
}

struct FilesClipboardSettingsPane: View {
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
                        ReceivingFolderLabel(folder: folder)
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
                    .noteStyle()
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

/// The receiving folder as the Finder shows it: its icon and name. The full path shows on hover (DKS-546).
struct ReceivingFolderLabel: View {
    let folder: URL

    var body: some View {
        let path = Self.path(of: folder)
        HStack(spacing: 4) {
            Image(nsImage: Self.icon(atPath: path))
                .resizable()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Text(verbatim: Self.name(of: folder))
                .foregroundStyle(Color.noteText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(path)
    }

    static func path(of folder: URL) -> String { folder.path(percentEncoded: false) }

    /// The Finder's name for it, such as a localized one; a folder that does not exist yet gets its last component.
    static func name(of folder: URL) -> String {
        FileManager.default.displayName(atPath: path(of: folder))
    }

    /// A folder that does not exist yet, such as the standard one before the first transfer, still gets a folder icon.
    private static func icon(atPath path: String) -> NSImage {
        FileManager.default.fileExists(atPath: path)
            ? NSWorkspace.shared.icon(forFile: path) : NSWorkspace.shared.icon(for: .folder)
    }
}

/// What the controller says about signing out, shared by the main window and the settings.
enum ControllerAccountText {
    static let signOutNote = "退出登录后控制端会断开，回到登录窗口。"

    /// The ellipsis: an alert asks first.
    static let signOutTitle = "退出登录…"

    /// Asks before signing out, since signing out ends the current session.
    @MainActor static func signOut(_ controller: ControllerSessionEngine) {
        guard ConfirmationAlert.confirm(makeSignOutAlert()) else { return }
        Task { await controller.signOut() }
    }

    /// 「取消」 is the default button and 「退出登录」 is red (DKS-548 H1).
    @MainActor static func makeSignOutAlert(cancelTitle: String = "取消") -> NSAlert {
        ConfirmationAlert.make(message: "退出登录？", information: "会结束当前会话。" + signOutNote, action: "退出登录",
                               cancelTitle: cancelTitle)
    }
}

/// The account and the Go service address. The address changes in the same sheet as in the sign-in window, and is
/// saved there (DKS-546); the controller name is in 「通用」.
struct AccountServerSettings: View {
    /// The Go service address the user typed; empty means the built-in one.
    let serverAddress: String
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    /// Saves a new address and registers there.
    let saveServerAddress: (String) -> Void
    var builtInAddress = ServerAddress.builtIn
    @State private var editsServerAddress = false

    static let serverAddressNote = "留空使用内置地址。改了地址并保存后，控制端连到新的 Go 服务，进行中的会话会断开。"

    var body: some View {
        Form {
            // The full settings open only after signing in (DKS-509); signing out returns to the sign-in window.
            if let signedIn = account.credential {
                Section("账号") {
                    LabeledContent("当前账号") {
                        HStack {
                            Text(verbatim: signedIn.email)
                                .foregroundStyle(Color.noteText)
                            Button(ControllerAccountText.signOutTitle) { ControllerAccountText.signOut(controller) }
                        }
                    }
                    Text(ControllerAccountText.signOutNote)
                        .noteStyle()
                }
            }
            Section("Go 服务") {
                LabeledContent("Go 服务地址") {
                    HStack {
                        Text(verbatim: Self.addressSummary(override: serverAddress, builtIn: builtInAddress))
                            .foregroundStyle(Color.noteText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button("修改…") { editsServerAddress = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $editsServerAddress) {
            ServerAddressSettings(controller: controller, serverAddress: serverAddress, note: Self.serverAddressNote) {
                address in
                saveServerAddress(address)
                editsServerAddress = false
            } cancel: {
                editsServerAddress = false
            }
            .frame(width: 440)
        }
    }

    /// The address the controller registers with: the one the user typed, or the built-in one marked as such.
    static func addressSummary(override: String, builtIn: String) -> String {
        let typed = ServerAddress.resolve(override: override, builtInAddress: "")
        if !typed.isEmpty { return typed }
        return builtIn.isEmpty ? "内置地址" : "\(builtIn)（内置地址）"
    }
}

/// The Go service address with 「测试连接」: one registration without the credential that only checks the address.
/// Shared by the account settings and the sign-in window's 「修改 Go 服务地址…」(DKS-509).
struct ServerAddressField: View {
    let controller: ControllerSessionEngine
    @Binding var address: String
    /// The controller name the test registers with; the test needs one.
    let name: String
    @State private var testResult: Result<Void, any Error>? = nil
    @State private var testTask: Task<Void, Never>? = nil

    var body: some View {
        LabeledContent("Go 服务地址") {
            HStack(spacing: 8) {
                TextField("Go 服务地址", text: $address, prompt: Text(ServerAddress.builtIn))
                    .labelsHidden()
                Button("测试连接", action: testConnection)
                    .disabled(name.isEmpty || testTask != nil)
            }
        }
        .onChange(of: name) { clearFeedback() }
        .onChange(of: address) { clearFeedback() }
        .onDisappear { clearFeedback() }
        if testTask != nil {
            ProgressView("正在测试…").controlSize(.small)
        } else if let testResult {
            switch testResult {
            case .success:
                Text("连接成功").foregroundStyle(.green)
            case let .failure(error):
                Text("测试失败：\(error.localizedDescription)").foregroundStyle(Color.errorText)
            }
        }
    }

    private func testConnection() {
        let address = ServerAddress.resolve(override: address)
        let name = name
        testResult = nil
        testTask = Task {
            let result: Result<Void, any Error>
            do {
                try await controller.testConnection(to: address, name: name)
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
    }
}
