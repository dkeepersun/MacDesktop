public enum SessionState: Equatable, Sendable {
    case idle
    case connecting
    case reconnecting
    case direct
    case relay
    case disconnected(DisconnectReason)

    public var active: Bool {
        switch self {
        case .connecting, .reconnecting, .direct, .relay: true
        case .idle, .disconnected: false
        }
    }

    public var label: String {
        switch self {
        case .idle: "无会话"
        case .connecting: "连接中"
        case .reconnecting: "正在重新连接…"
        case .direct: "直连"
        case .relay: "中继"
        case .disconnected(let reason):
            switch reason {
            // Sessions ended on purpose, as whole sentences (DKS-541). The admin console shows the same words, so
            // they do not speak to「你」: the controller says「你断开了会话」itself (`stateLabel`).
            case .peerEnded: "会话已结束"
            case .controllerDisconnected: "控制端断开了会话"
            case .hostDisconnected: "主机已下线，会话已结束"
            case .hostEndedSession: "Mac mini 上有人断开了会话"
            case .hostUpdating: "Mac mini 正在安装更新，会话已结束"
            case .hostGoServiceTimeout: "已断开（主机连续 10 分钟连不上 Go 服务）"
            case .networkInterrupted, .networkPathChanged: "已断开（网络中断）"
            case .sharedDisplayChanged: "已断开（共享显示器已变化）"
            case .hostBusy: "已断开（主机已有会话）"
            case .hostPermissionsMissing: "已断开（主机屏幕录制和辅助功能不可用）"
            case .hostAccessibilityMissing: "已断开（主机缺少辅助功能权限）"
            case .hostScreenRecordingMissing: "已断开（主机屏幕录制不可用）"
            case .relayNotConfigured: "已断开（无法建立连接：直连不通，Go 服务没有配置 TURN 中继）"
            case .relayUnreachable: "已断开（无法建立连接：直连不通，也连不上 TURN 中继）"
            case .hostOffline: "已断开（Mac mini 已离线，可能已休眠或断网）"
            case .serverUnreachable: "已断开（连不上 Go 服务，请检查本机网络）"
            case .reconnectTimedOut: "已断开（网络中断，重连超时）"
            case .other: "已断开（其他原因）"
            }
        }
    }
}

public enum PeerPath: String, Sendable {
    case direct, relay, connecting
    case failed = "peerFailed"
    case iceFailed, networkPathChanged

    public init(localCandidateType: ICECandidateType?, remoteCandidateType: ICECandidateType?) {
        switch ICEConnectionPath(local: localCandidateType, remote: remoteCandidateType) {
        case .direct: self = .direct
        case .relay: self = .relay
        case nil: self = .connecting
        }
    }
}

public typealias PeerPathHandler = @MainActor (PeerPath) async -> Void
