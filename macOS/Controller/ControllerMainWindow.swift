import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

/// The main window's content: the host cards in the middle, 「+」 in the toolbar to add a shared host, the Go service
/// and the account in the status bar at the bottom, and a banner only while a permission needs attention (DKS-544).
/// It lives outside `ControllerApp` so the UI snapshots render it off screen (DKS-516).
struct ControllerMainWindow: View {
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    let updates: ControllerUpdates
    /// Asks the host for a session and shows the session window once it started.
    let connect: (Device) -> Void
    let restartForKeyboardCapture: () -> Void
    @State private var addsShareCode = false
    @State private var explainsAddingHosts = false

    /// The window is never shorter: a row of cards and the status bar fit (DKS-544).
    static let minimumSize = CGSize(width: 360, height: 420)

    var body: some View {
        VStack(spacing: 0) {
            if hasPermissionIssue {
                permissionBanner
                Divider()
            }
            if controller.shareCodeNotice != nil || !controller.pendingShareCodes.isEmpty {
                shareCodeBanner
                Divider()
            }
            hostList
            if case .disconnected = controller.state {
                Divider()
                Text(controller.stateLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            Divider()
            statusBar
        }
        .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { addsShareCode = true } label: {
                    Label(Self.addShareCodeTitle, systemImage: "plus")
                }
                .help(Self.addShareCodeTitle)
                .disabled(!signedInAndConnected)
            }
        }
        .sheet(isPresented: $addsShareCode) {
            AddShareCodeSheet { code in controller.addShareCode(code) }
        }
    }

    static let addShareCodeTitle = "用分享码添加主机…"

    /// The account's host list arrived, rather than not having arrived yet.
    private var signedInAndConnected: Bool {
        guard account.credential != nil, case .connected = controller.serverStatus else { return false }
        return true
    }

    // MARK: Status bar

    /// The Go service on the left, the account on the right: always there, never in the way of the hosts.
    private var statusBar: some View {
        let status = controller.serverStatus
        let (tone, message) = status.mainWindowRow
        let color = switch tone {
        case .connected: Color.green
        case .connecting: Color.yellow
        case .failed: Color.red
        }
        return HStack(spacing: 8) {
            statusDot(color)
            Text(message)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(message)
            if case .failed(.replaced) = status {
                Button("重试", action: controller.retryConnection)
                    .controlSize(.small)
                    .fixedSize()
            } else if case .failed(.upgradeRequired) = status {
                Button("检查更新…", action: updates.checkForUpdates)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!updates.canCheckForUpdates)
                    .help(updates.unavailableReason ?? "")
            }
            Spacer(minLength: 12)
            if let signedIn = account.credential {
                let accountLabel = "账号 \(signedIn.email)"
                Menu {
                    Text(verbatim: accountLabel)
                    Divider()
                    Button(ControllerAccountText.signOutTitle) { ControllerAccountText.signOut(controller) }
                } label: {
                    Label {
                        Text(signedIn.email).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        symbol("person.crop.circle", describedAs: accountLabel)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: false, vertical: true)
                // In a narrow window the Go service's address gives way first: the account says who is signed in.
                .layoutPriority(1)
                .help(accountLabel)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    // MARK: Banners

    private var hasPermissionIssue: Bool {
        !controller.accessibilityGranted || controller.keyboardCaptureStatus == .captureFailed
    }

    /// Only while something needs attention: with everything granted the window says nothing about permissions.
    private var permissionBanner: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("权限需要处理")
                    .font(.callout.weight(.semibold))
                ControllerPermissionRows(controller: controller, inSession: false,
                                         restartForKeyboardCapture: restartForKeyboardCapture)
                    .font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.1))
    }

    /// Adding a host another user shared (DKS-508): what is under way, or why it did not work. Also while offline,
    /// such as why a shared host was not removed (DKS-543).
    private var shareCodeBanner: some View {
        HStack(spacing: 8) {
            if let notice = controller.shareCodeNotice {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("知道了", action: controller.dismissShareCodeNotice)
                    .buttonStyle(.link)
            } else {
                ProgressView().controlSize(.small)
                Text("正在添加别人分享的主机…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: Hosts

    /// While the Go service is out of reach the last list stays, greyed out (DKS-543): only a list the Go service
    /// sent says there are no hosts.
    private var hostList: some View {
        Group {
            switch controller.hostListEmptyState {
            case .noHosts:
                ContentUnavailableView {
                    Label("暂无主机", systemImage: "macmini")
                } description: {
                    Text("在 Mac mini 上安装主机并登录同一账号。")
                } actions: {
                    Button("如何添加主机") { explainsAddingHosts = true }
                        .popover(isPresented: $explainsAddingHosts) { AddingHostsHelp() }
                    Button(Self.addShareCodeTitle) { addsShareCode = true }
                        .disabled(!signedInAndConnected)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .waitingForGoService:
                ContentUnavailableView {
                    Label("正在连接 Go 服务…", systemImage: "network")
                } description: {
                    Text("连上之后，这里列出同一账号下的主机。")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case nil:
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 60)) { timeline in
                        HostCardGridLayout {
                            ForEach(controller.listedHosts, id: \.installationID) { host in
                                hostCard(host, at: timeline.date)
                            }
                        }
                    }
                    .padding(16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// The thumbnail on top, then the name, its state on a line of its own, what the host reported, and at the
    /// bottom when it was last connected and 「连接」. Every card of a row is as tall as the tallest, so the bottom
    /// lines of a row line up (DKS-544).
    private func hostCard(_ host: Device, at date: Date) -> some View {
        let activity = controller.hostActivity(for: host)
        let hostStatus = controller.hostCardStatus(for: host)
        let stale = controller.listedHostsAreStale
        return VStack(alignment: .leading, spacing: 10) {
            HostPreview(name: host.name, preview: controller.hostPreview(for: host),
                        offlineLabel: host.online ? nil : activity.statusLabel(online: false, at: date))
            HStack(alignment: .top, spacing: 10) {
                // The same Mac mini online or offline, greyed out when it is not there (DKS-544).
                Image(systemName: "macmini")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(host.online && !stale ? Color.accentColor : .secondary)
                    .frame(width: 32, height: 32)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(host.name)
                        .font(.headline)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(host.name)
                    hostState(host, activity: activity, stale: stale, at: date)
                }
            }
            hostStatusLines(host, status: hostStatus)
            Spacer(minLength: 0)
            hostCardActions(host, activity: activity)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The last list from a lost connection: what the card says may be out of date (DKS-543).
        .opacity(stale ? 0.5 : 1)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary)
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 11))
        .contextMenu {
            if host.shared { removeButton(host) }
        }
    }

    /// Online or offline on a line of its own, with the tag of a shared host after it (DKS-544).
    private func hostState(_ host: Device, activity: ControllerHostActivity, stale: Bool, at date: Date) -> some View {
        HStack(spacing: 6) {
            // A card kept from a lost connection does not claim what the host was doing then (DKS-543).
            if stale {
                statusDot(.gray)
                Text("状态未知")
            } else {
                statusDot(host.online ? .green : .gray)
                Text(activity.statusLabel(online: host.online, at: date))
            }
            if host.shared {
                Text("别人分享")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .help("这台主机属于另一个账号，是对方用分享码分享给你的。")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    /// What the host reported: its labels on a line of their own, each after its symbol and in an orange that reads at
    /// 4.5:1 (DKS-548 I2), then one short sentence and 「详情」 (DKS-543).
    @ViewBuilder private func hostStatusLines(_ host: Device, status: [HostCardStatus]) -> some View {
        if let first = status.first {
            VStack(alignment: .leading, spacing: 3) {
                // On one line while they fit, one under the other otherwise.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { statusLabels(status) }
                    VStack(alignment: .leading, spacing: 2) { statusLabels(status) }
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(first.summary)
                        .fixedSize(horizontal: false, vertical: true)
                    HostStatusDetails(hostName: host.name, status: status)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// Each label after its symbol, which VoiceOver skips: the label says it.
    private func statusLabels(_ status: [HostCardStatus]) -> some View {
        ForEach(status, id: \.label) { item in
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Image(systemName: item.symbol)
                    .accessibilityHidden(true)
                Text(item.label)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Color.warningText)
        }
    }

    /// When it was last connected, and 「连接」: no button for an offline host, a plain disabled one while connecting
    /// has to wait (DKS-544). A shared host's 「移除…」 is in 「…」 and the context menu, so its name keeps the room.
    private func hostCardActions(_ host: Device, activity: ControllerHostActivity) -> some View {
        HStack(spacing: 8) {
            Group {
                if let lastConnected = activity.lastConnected {
                    Text("上次连接 \(lastConnected.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("尚未连接")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Spacer(minLength: 0)
            if host.shared {
                MoreActionsButton(hostName: host.name, canRemove: controller.canRemoveSharedHost(host)) {
                    removeSharedHost(host)
                }
            }
            switch controller.connectButton(for: host) {
            case .enabled:
                connectButton(host).buttonStyle(.borderedProminent)
            case .disabled:
                connectButton(host).buttonStyle(.bordered).disabled(true)
            case .hidden:
                // Keeps the button's height, so 「上次连接」 sits on the same line as on the other cards of the row.
                connectButton(host).buttonStyle(.bordered).hidden().accessibilityHidden(true)
            }
        }
    }

    private func connectButton(_ host: Device) -> some View {
        Button("连接") { connect(host) }
            .accessibilityLabel("连接 \(host.name)")
    }

    private func removeButton(_ host: Device) -> some View {
        Button(RemoveSharedHostText.title, role: .destructive) { removeSharedHost(host) }
            .disabled(!controller.canRemoveSharedHost(host))
            .help(RemoveSharedHostText.help)
            .accessibilityLabel("移除别人分享的 \(host.name)")
    }

    private func removeSharedHost(_ host: Device) {
        guard ConfirmationAlert.confirm(RemoveSharedHostText.makeAlert(hostName: host.name)) else { return }
        controller.removeSharedHost(host)
    }
}

/// 「…」 on a shared host's card (DKS-544): opens a menu with 「移除…」, like the card's context menu. A button that
/// opens an `NSMenu` rather than a SwiftUI `Menu`, whose pop-up button VoiceOver would name after the symbol only.
private struct MoreActionsButton: View {
    let hostName: String
    let canRemove: Bool
    let remove: () -> Void

    var body: some View {
        Button(action: showMenu) {
            Image(systemName: "ellipsis.circle")
        }
        .buttonStyle(.borderless)
        .help("更多操作")
        .accessibilityLabel("\(hostName) 的更多操作")
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = ClosureMenuItem(title: RemoveSharedHostText.title, perform: remove)
        item.isEnabled = canRemove
        item.toolTip = RemoveSharedHostText.help
        menu.addItem(item)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}

/// 「移除…」 of a shared host, the same in 「…」 and in the card's context menu.
enum RemoveSharedHostText {
    static let title = "移除…"
    static let help = "不再使用这台别人分享的主机，同时删掉存着的分享码"

    /// 「取消」 is the default button and 「移除」 is red (DKS-548 H1).
    @MainActor static func makeAlert(hostName: String, cancelTitle: String = "取消") -> NSAlert {
        ConfirmationAlert.make(message: "移除「\(hostName)」？",
                               information: "会结束和它的会话，并删掉存着的分享码。之后要再输入分享码才能使用。",
                               action: "移除", cancelTitle: cancelTitle)
    }
}

/// A menu item that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(title: String, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { perform() }
}

/// The cards in equal columns, centred; each card as tall as the tallest of its row, tops aligned (DKS-544). The
/// arithmetic is `HostCardGrid`'s.
struct HostCardGridLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Without a width, as wide as two columns can be.
        let width = proposal.width ?? HostCardGrid.maximumColumnWidth * 2 + HostCardGrid.spacing
        let grid = HostCardGrid(width: width, cardCount: subviews.count)
        return CGSize(width: width, height: grid.height(heights: heights(of: subviews, in: grid)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = HostCardGrid(width: bounds.width, cardCount: subviews.count)
        for (subview, frame) in zip(subviews, grid.frames(heights: heights(of: subviews, in: grid))) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func heights(of subviews: Subviews, in grid: HostCardGrid) -> [CGFloat] {
        subviews.map { $0.sizeThatFits(ProposedViewSize(width: grid.columnWidth, height: nil)).height }
    }
}

/// Accessibility and keyboard capture, in the main window's permission banner and the session window's popover.
struct ControllerPermissionRows: View {
    let controller: ControllerSessionEngine
    let inSession: Bool
    let restartForKeyboardCapture: () -> Void

    var body: some View {
        let forwardingLabel = controller.keyboardCaptureActive ? "转发中" : "转发已关闭"
        let captureStatus = controller.keyboardCaptureStatus
        let permissionStatus = !inSession && captureStatus == .disabled ? .sessionOnly : captureStatus
        VStack(alignment: .leading, spacing: 6) {
            PermissionRow("辅助功能", status: controller.accessibilityStatus) {
                HStack(spacing: 6) {
                    // The banner offers the reset only after 「授权」 (DKS-544); the session's popover as before.
                    ForEach(inSession ? controller.accessibilityActions : controller.accessibilityActionsOutsideSession,
                            id: \.self) { action in
                        if action == .authorize {
                            if !inSession { authorizeAccessibility(action.label) }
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
                if inSession && !controller.accessibilityGranted {
                    authorizeAccessibility("授权辅助功能")
                } else if controller.keyboardCaptureNeedsRestart {
                    Button(PermissionAction.restart.label + "控制端", action: restartForKeyboardCapture)
                        .disabled(controller.accessibilityResetInProgress)
                } else if inSession {
                    SessionKeyboardForwardingToggle(controller: controller)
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

/// 「详情」 on a host card (DKS-543): every label the host reported, with all there is to say about it.
private struct HostStatusDetails: View {
    let hostName: String
    let status: [HostCardStatus]
    @State private var isShown = false

    var body: some View {
        Button("详情") { isShown = true }
            .buttonStyle(.link)
            // The card's details are secondary; the link keeps its own colour.
            .foregroundStyle(.tint)
            .font(.caption)
            .accessibilityLabel("\(hostName) 的状态详情")
            .popover(isPresented: $isShown, arrowEdge: .bottom) { HostStatusDetailsList(status: status) }
    }
}

/// What 「详情」 opens: every label with its whole hint, one under the other.
struct HostStatusDetailsList: View {
    let status: [HostCardStatus]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(status, id: \.label) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.label).font(.headline)
                    Text(item.hint)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(width: 320, alignment: .leading)
        .padding(14)
    }
}

/// How a host gets into the list (DKS-543), behind 「如何添加主机」 when the account has none yet.
struct AddingHostsHelp: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("添加主机").font(.headline)
            Text("1. 在 Mac mini 上安装 MacDesktop Host，打开后用这个账号登录。")
            Text("2. 按主机窗口里的步骤授权屏幕录制和辅助功能。")
            Text("3. 主机连上 Go 服务后，会自动出现在这里。")
            Text("要用另一个账号的主机，请对方在主机设置里生成分享码，再点工具栏上的「+」（用分享码添加主机）。")
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 340, alignment: .leading)
        .padding(14)
    }
}

/// The top of a host card (DKS-515): the host's screen thumbnail in a 16:10 frame, filled and cropped to keep its
/// proportions, or a placeholder with the first letter of its name. Offline, the placeholder is dimmed and says so.
private struct HostPreview: View {
    let name: String
    let preview: HostCardPreview
    let offlineLabel: String?

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .overlay { content }
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary)
                    .allowsHitTesting(false)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder private var content: some View {
        switch preview {
        case let .thumbnail(thumbnail):
            if let image = NSImage(data: thumbnail.jpeg) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .help("\(thumbnail.capturedAt.formatted(date: .omitted, time: .shortened)) 的画面")
            } else {
                placeholder(Text(name.prefix(1).uppercased()))
            }
        case let .placeholder(initial):
            placeholder(Text(initial))
        case .screenLocked:
            placeholder(Label("已锁屏", systemImage: "lock.fill").labelStyle(.titleAndIcon).font(.headline))
        case let .offline(initial):
            placeholder(Text(initial))
                .opacity(0.45)
                .overlay(alignment: .bottomLeading) {
                    if let offlineLabel {
                        Text(offlineLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                            .padding(8)
                    }
                }
        }
    }

    private func placeholder(_ label: some View) -> some View {
        ZStack {
            Rectangle().fill(.quaternary)
            label
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }

    private var accessibilityLabel: String {
        switch preview {
        case .thumbnail: "\(name) 的屏幕缩略图"
        case .placeholder: "\(name) 没有屏幕缩略图"
        case .screenLocked: "\(name) 已锁屏"
        case .offline: offlineLabel.map { "\(name) \($0)" } ?? "\(name) 离线"
        }
    }
}

/// Asks for a share code someone gave you (DKS-508). The host it unlocks appears in the list, marked as shared.
struct AddShareCodeSheet: View {
    let add: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("用分享码添加主机").font(.headline)
            Text("输入别人在主机设置里生成的分享码。添加后，你能连接并控制那一台主机，看不到对方账号里的其他设备。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("分享码", text: $code, prompt: Text(verbatim: "XXXX-XXXX-XXXX"))
                .font(.body.monospaced())
                .onSubmit(submit)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("添加", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func submit() {
        add(code)
        dismiss()
    }
}

/// An SF Symbol for the label of a `Menu`: the menu is an AppKit pop-up button, which VoiceOver names after its
/// image's description rather than SwiftUI's `accessibilityLabel` (DKS-544).
private func symbol(_ name: String, describedAs description: String) -> Image {
    NSImage(systemSymbolName: name, accessibilityDescription: description).map(Image.init(nsImage:))
        ?? Image(systemName: name)
}

private func statusDot(_ color: Color) -> some View {
    Circle()
        .fill(color)
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
}
