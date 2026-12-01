import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

/// The main window's content: the Go service, the account, the permissions and the host cards. It lives outside
/// `ControllerApp` so the UI snapshots render it off screen (DKS-516).
struct ControllerMainWindow: View {
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    /// Asks the host for a session and shows the session window once it started.
    let connect: (Device) -> Void
    let restartForKeyboardCapture: () -> Void
    @State private var showsPermissions = false
    @State private var addsShareCode = false
    @State private var explainsAddingHosts = false

    var body: some View {
        VStack(spacing: 0) {
            serverStatusRow
            Divider()
            accountRow
            Divider()
            permissionPanel
            Divider()
            hostCards
            if case .disconnected = controller.state {
                Divider()
                Text(controller.stateLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(10)
            }
        }
        .frame(minWidth: 360, minHeight: 300)
    }

    private var accountRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let signedIn = account.credential {
                Text(verbatim: "账号 \(signedIn.email)")
                    .font(.callout)
                    .lineLimit(1)
                    .help(signedIn.email)
                Spacer(minLength: 0)
                Button("退出登录") { ControllerAccountText.signOut(controller) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    /// The account's host list arrived and it is empty, rather than not having arrived yet.
    private var signedInAndConnected: Bool {
        guard account.credential != nil, case .connected = controller.serverStatus else { return false }
        return true
    }

    private var serverStatusRow: some View {
        let (tone, message) = controller.serverStatus.mainWindowRow
        let color = switch tone {
        case .connected: Color.green
        case .connecting: Color.yellow
        case .failed: Color.red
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
            ControllerPermissionRows(controller: controller, inSession: false,
                                     restartForKeyboardCapture: restartForKeyboardCapture)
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
        VStack(spacing: 0) {
            // Also while offline with something to say, such as why a shared host was not removed (DKS-543).
            if signedInAndConnected || account.credential != nil && controller.shareCodeNotice != nil {
                shareCodeRow
                Divider()
            }
            hostList
        }
        .sheet(isPresented: $addsShareCode) {
            AddShareCodeSheet { code in controller.addShareCode(code) }
        }
    }

    /// Adding a host another user shared (DKS-508): only after signing in, like everything else.
    private var shareCodeRow: some View {
        HStack(spacing: 8) {
            if let notice = controller.shareCodeNotice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                Button("知道了", action: controller.dismissShareCodeNotice)
                    .buttonStyle(.link)
            } else if !controller.pendingShareCodes.isEmpty {
                ProgressView().controlSize(.small)
                Text("正在添加别人分享的主机…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("用分享码添加主机…") { addsShareCode = true }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// While the Go service is out of reach the last list stays, greyed out (DKS-543): only a list the Go service
    /// sent says there are no hosts.
    private var hostList: some View {
        Group {
            switch controller.hostListEmptyState {
            case .noHosts:
                ContentUnavailableView {
                    Label("暂无主机", systemImage: "desktopcomputer")
                } description: {
                    Text("在 Mac mini 上安装主机并登录同一账号。")
                } actions: {
                    Button("如何添加主机") { explainsAddingHosts = true }
                        .popover(isPresented: $explainsAddingHosts) { AddingHostsHelp() }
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
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 12)], spacing: 12) {
                            ForEach(controller.listedHosts, id: \.installationID) { host in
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
        let hostStatus = controller.hostCardStatus(for: host)
        let serverReady = switch controller.serverStatus {
        case .connected: true
        case .reconnecting, .failed: false
        }
        return VStack(alignment: .leading, spacing: 10) {
            HostPreview(name: host.name, preview: controller.hostPreview(for: host),
                        offlineLabel: host.online ? nil : activity.statusLabel(online: false, at: date))
            hostCardDetails(host, activity: activity, hostStatus: hostStatus, serverReady: serverReady, at: date)
        }
        .padding(12)
        // The last list from a lost connection: what the card says may be out of date (DKS-543).
        .opacity(controller.listedHostsAreStale ? 0.5 : 1)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary)
                .allowsHitTesting(false)
        }
    }

    private func hostCardDetails(
        _ host: Device, activity: ControllerHostActivity, hostStatus: [HostCardStatus], serverReady: Bool, at date: Date
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(host.online ? Color.accentColor : .secondary)
                .frame(width: 36, height: 36)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .help(host.name)
                    if host.shared {
                        Text("别人分享")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                            .help("这台主机属于另一个账号，是对方用分享码分享给你的。")
                    }
                }
                HStack(spacing: 6) {
                    // A card kept from a lost connection does not claim what the host was doing then (DKS-543).
                    if controller.listedHostsAreStale {
                        statusDot(.gray)
                        Text("状态未知")
                    } else {
                        statusDot(host.online ? .green : .gray)
                        Text(activity.statusLabel(online: host.online, at: date))
                    }
                    if !hostStatus.isEmpty {
                        Text(hostStatus.map(\.label).joined(separator: " · "))
                            .foregroundStyle(.orange)
                    }
                }
                // One short sentence on the card; everything in 「详情」 (DKS-543).
                if let first = hostStatus.first {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(first.summary)
                            .fixedSize(horizontal: false, vertical: true)
                        HostStatusDetails(hostName: host.name, status: hostStatus)
                    }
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
            Button("连接") { connect(host) }
                .buttonStyle(.borderedProminent)
                .disabled(!serverReady || !host.online || controller.state == .reconnecting ||
                          hostStatus.contains(where: \.blocksConnecting) ||
                          (controller.state.active && controller.sessionHostID != host.installationID))
                .accessibilityLabel("连接 \(host.name)")
            if host.shared {
                Button("移除") { removeSharedHost(host) }
                    .disabled(!controller.canRemoveSharedHost(host))
                    .help("不再使用这台别人分享的主机，同时删掉存着的分享码")
                    .accessibilityLabel("移除别人分享的 \(host.name)")
            }
        }
    }

    private func removeSharedHost(_ host: Device) {
        let alert = NSAlert()
        alert.messageText = "移除「\(host.name)」？"
        alert.informativeText = "会结束和它的会话，并删掉存着的分享码。之后要再输入分享码才能使用。"
        alert.addButton(withTitle: "移除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        controller.removeSharedHost(host)
    }
}

/// Accessibility and keyboard capture, in the main window's permission panel and the session window's popover.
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
                    ForEach(controller.accessibilityActions, id: \.self) { action in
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
            Text("要用另一个账号的主机，请对方在主机设置里生成分享码，再点「用分享码添加主机…」。")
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

private func statusDot(_ color: Color) -> some View {
    Circle()
        .fill(color)
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
}
