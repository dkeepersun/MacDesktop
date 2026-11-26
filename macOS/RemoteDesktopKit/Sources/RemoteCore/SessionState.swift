public enum SessionState: Equatable, Sendable {
    case idle
    case connecting
    case direct
    case disconnected(DisconnectReason)

    public var canDisconnect: Bool { self == .connecting || self == .direct }

    public var description: String {
        switch self {
        case .idle: "暂无会话"
        case .connecting: "连接中"
        case .direct: "直连"
        case .disconnected(let reason):
            "已断开 · " + reason.description
        }
    }
}

private extension DisconnectReason {
    var description: String {
        switch self {
        case .peerEnded: "手动结束会话"
        case .hostDisconnected: "主机断开"
        case .controllerDisconnected: "控制端断开"
        case .networkInterrupted: "网络中断"
        case .sharedDisplayChanged: "共享显示器已变化"
        case .hostBusy: "主机已有会话"
        }
    }
}

public enum PeerConnectionChange: Sendable {
    case connecting, direct, failed
}

public typealias ConnectionChangeHandler = @MainActor (PeerConnectionChange) async -> Void
