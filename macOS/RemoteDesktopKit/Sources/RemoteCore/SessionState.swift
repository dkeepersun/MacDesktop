public enum SessionState: Equatable, Sendable {
    case idle
    case connecting
    case direct
    case accessKeyInvalid
    case disconnected(DisconnectReason)

    public var active: Bool { self == .connecting || self == .direct }

    public var label: String {
        switch self {
        case .idle: "无会话"
        case .connecting: "连接中"
        case .direct: "直连"
        case .accessKeyInvalid: "访问密钥无效"
        case .disconnected(let reason):
            switch reason {
            case .peerEnded: "已断开（会话已结束）"
            case .controllerDisconnected: "已断开（控制端断开）"
            case .hostDisconnected: "已断开（主机断开）"
            case .networkInterrupted: "已断开（网络中断）"
            case .sharedDisplayChanged: "已断开（共享显示器已变化）"
            case .hostBusy: "已断开（主机已有会话）"
            case .hostPermissionsMissing: "已断开（主机屏幕录制和辅助功能不可用）"
            case .hostAccessibilityMissing: "已断开（主机缺少辅助功能权限）"
            case .hostScreenRecordingMissing: "已断开（主机屏幕录制不可用）"
            }
        }
    }
}

public enum PeerPath: Sendable {
    case direct, connecting, failed
}

public typealias PeerPathHandler = @MainActor (PeerPath) async -> Void
