import Foundation
import RemoteCore

let unknownControllerName = "未知控制端"

public enum HostMenuIcon: Equatable {
    case idle, connecting, active, error
}

public struct HostMenuStatus {
    public enum Action: Equatable {
        case retryGoService, openPermissions, openSignIn
        /// The host window, where 「检查更新…」 and 「重试」 are (DKS-543).
        case openUpdate
        case showSessionRecovery(String, disconnectInstallationID: String? = nil)
    }

    public struct Row {
        /// On a line of its own above `status` (DKS-547): the session's controller, whose name can be long.
        public let subject: String?
        public let status: String
        public let action: Action?

        /// `subject` and `status` on one line, as the recovery alert's title.
        public var detail: String { subject.map { "\($0) · \(status)" } ?? status }

        init(_ status: String, subject: String? = nil, action: Action? = nil) {
            self.subject = subject
            self.status = status
            self.action = action
        }
    }

    public let goService: Row
    public let permissions: Row
    public let session: Row
    /// Shown while the shared display runs a mode chosen for the session's controller (DKS-269).
    public let displayAdjustment: String?
    /// The menu lists each permission only while one needs the user; otherwise the 「权限」 row alone sums them up
    /// (DKS-547). Not while they are being checked, nor before signing in, when nothing is checked.
    public internal(set) var showsPermissionDetails = false

    static let displayAdjustedNotice = "已为远程会话调整分辨率"
}

extension HostGoServiceConnectionState {
    var menuRow: HostMenuStatus.Row {
        switch self {
        case .connecting: .init("正在连接", action: .retryGoService)
        case .connected: .init("已连接")
        case .reconnecting(let reason): .init("正在重连 · 上次：\(reason)", action: .retryGoService)
        case .unavailable(let reason): .init("连不上 · \(reason)", action: .retryGoService)
        // Like the host window's 「需要更新主机」 (DKS-543).
        case .upgradeRequired(let minimumAppVersion):
            .init("需要更新主机 · \(SignalingExit.upgradePrompt(minimumAppVersion: minimumAppVersion))", action: .openUpdate)
        case .signedOut, .accountRequired: .init("未登录 · 登录…", action: .openSignIn)
        }
    }
}

extension HostPermissions {
    /// A permission the user has to grant: a required one, or notifications turned off. Not one being checked.
    /// The menu lists the permissions then, and the setup window keeps step 2 open (DKS-547).
    public func needUser(notification: PermissionStatus) -> Bool {
        requiresGuidance || notification == .disabled
    }

    func menuRow(notification: PermissionStatus) -> HostMenuStatus.Row {
        var problems: [String] = []
        switch screenRecording {
        case .missing: problems.append("屏幕录制未授权")
        case .checking: problems.append("正在检测屏幕录制")
        case .needsRestart: problems.append("屏幕录制需重启生效")
        case .available: break
        }
        if !accessibility { problems.append("辅助功能未授权") }
        if notification == .disabled { problems.append("通知未授权") }
        if notification == .checking { problems.append("正在检测通知") }
        if problems.isEmpty { return .init("全部正常") }
        return .init(problems.joined(separator: "、"), action: .openPermissions)
    }
}

extension HostSessionState {
    /// Whole minutes, as the menu shows them while it refreshes once a minute (DKS-276).
    static func connectedTime(_ elapsed: Duration) -> String {
        let minutes = Int(elapsed.components.seconds / 60)
        let hours = minutes / 60
        return switch (hours, minutes % 60) {
        case (0, 0): "不到 1 分钟"
        case (0, let minutes): "\(minutes) 分钟"
        case (let hours, 0): "\(hours) 小时"
        case (let hours, let minutes): "\(hours) 小时 \(minutes) 分"
        }
    }

    var menuIcon: HostMenuIcon {
        switch self {
        case .idle: .idle
        case .connecting: .connecting
        case .direct, .relay: .active
        case .inputChannelClosed: .error
        case .disconnected(let reason): reason.endedNormally ? .idle : .error
        }
    }

    func menuRow(
        controller: String?, elapsed: Duration, roundTripMilliseconds: Double? = nil,
        captureInterruption: HostCaptureInterruption? = nil, installationID: String? = nil
    ) -> HostMenuStatus.Row {
        let controller = controller ?? unknownControllerName
        // A closed input channel keeps its own recovery hint.
        let shownInterruption: HostCaptureInterruption? = switch self {
        case .connecting, .direct, .relay: captureInterruption
        case .idle, .inputChannelClosed, .disconnected: nil
        }
        if let captureInterruption = shownInterruption {
            let action: HostMenuStatus.Action = switch captureInterruption {
            case .screenRecordingRevoked, .screenRecordingNeedsRestart: .openPermissions
            default: .showSessionRecovery(captureInterruption.fullGuidance, disconnectInstallationID: installationID)
            }
            return .init(captureInterruption.title, subject: controller, action: action)
        }
        switch self {
        case .idle:
            return .init("空闲")
        case .connecting:
            return .init("连接中", subject: controller)
        case .direct, .relay:
            // The network round trip, as the host's own WebRTC statistics last measured it (DKS-512).
            let latency = roundTripMilliseconds.map { " · \(Int($0.rounded())) ms" } ?? ""
            return .init("\(label)\(latency) · 已连接 \(Self.connectedTime(elapsed))", subject: controller)
        case .inputChannelClosed(let installationID):
            // A sentence about the controller, as the title of the recovery alert too (DKS-541).
            return .init("\(controller) \(label)",
                         action: .showSessionRecovery("画面可能还在共享。断开后，对方可以从控制端重新连接。",
                                                      disconnectInstallationID: installationID))
        case .disconnected(let reason):
            if reason.endedNormally { return .init("空闲 · \(label)") }
            let action: HostMenuStatus.Action = switch reason {
            case .hostPermissionsMissing, .hostAccessibilityMissing, .hostScreenRecordingMissing:
                .openPermissions
            case .sharedDisplayChanged:
                .showSessionRecovery("确认共享显示器可用后，从控制端重新连接。")
            case .hostBusy:
                .showSessionRecovery("等当前会话结束后，从控制端重新连接。")
            case .relayNotConfigured:
                .showSessionRecovery("直连不通，Go 服务也没有配置 TURN 中继。请管理员为 Go 服务配置 TURN 中继后，从控制端重新连接。")
            case .relayUnreachable:
                .showSessionRecovery("直连和 TURN 中继都不通。请管理员确认 TURN 中继在运行、端口可达后，从控制端重新连接。")
            default:
                .showSessionRecovery("检查主机和控制端的网络连接后，从控制端重新连接。")
            }
            return .init(label, action: action)
        }
    }
}

extension DisconnectReason {
    var endedNormally: Bool {
        switch self {
        case .peerEnded, .controllerDisconnected, .hostDisconnected, .hostEndedSession, .hostUpdating: true
        default: false
        }
    }
}
