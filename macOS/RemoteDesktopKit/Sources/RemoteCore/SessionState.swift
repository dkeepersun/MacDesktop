public enum SessionState: Equatable, Sendable {
    case idle, connecting, direct
    case disconnected(DisconnectReason)

    public var active: Bool { self == .connecting || self == .direct }

    public var title: String {
        switch self {
        case .idle: "无会话"
        case .connecting: "连接中"
        case .direct: "直连"
        case .disconnected(let reason):
            switch reason {
            case .peerEnded: "已断开 · 手动结束会话"
            case .controllerDisconnected: "已断开 · 控制端断开"
            case .hostDisconnected: "已断开 · 主机断开"
            case .sharedDisplayChanged: "已断开 · 共享显示器已变化"
            case .networkInterrupted: "已断开 · 网络中断"
            case .hostBusy: "已断开 · 主机已有会话"
            }
        }
    }
}
