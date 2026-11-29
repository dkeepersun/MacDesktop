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
            case .peerEnded: "已断开（会话已结束）"
            case .controllerDisconnected: "已断开（控制端断开）"
            case .hostDisconnected: "已断开（主机断开）"
            case .hostEndedSession: "主机已断开会话"
            case .networkInterrupted, .networkPathChanged: "已断开（网络中断）"
            case .sharedDisplayChanged: "已断开（共享显示器已变化）"
            case .hostBusy: "已断开（主机已有会话）"
            case .hostPermissionsMissing: "已断开（主机屏幕录制和辅助功能不可用）"
            case .hostAccessibilityMissing: "已断开（主机缺少辅助功能权限）"
            case .hostScreenRecordingMissing: "已断开（主机屏幕录制不可用）"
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
