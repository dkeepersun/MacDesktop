import RemoteCore

/// A short label next to a host card's online state, and what to do about it (DKS-276). It is a hint before
/// connecting and does not stop the connection; a host without screen recording still refuses the session.
public struct HostCardStatus: Equatable, Sendable {
    public let label: String
    public let hint: String
}

extension Device {
    /// What the host reported, the one that matters most first. Empty for offline hosts, hosts that predate
    /// DKS-276, and the session the viewing controller itself has with the host.
    func cardStatus(viewedBy installationID: String) -> [HostCardStatus] {
        guard role == .host, online else { return [] }
        var shown: [HostCardStatus] = []
        // The host's own report decides whether a session is on; inUseBy only names its controller.
        if status.contains(.inSession), let inUseBy, inUseBy.installationID != installationID {
            shown.append(.init(label: "正被 \(inUseBy.name) 使用", hint: "主机同时只接受一个控制端，等当前会话结束后再连接。"))
        }
        if status.contains(.screenRecordingMissing) {
            shown.append(.init(label: "无法显示画面",
                               hint: "主机屏幕录制不可用。请检查屏幕录制授权，若已授权，请重启主机。"))
        }
        if status.contains(.screenLocked) {
            shown.append(.init(label: "已锁屏", hint: HostCaptureInterruption.screenLocked.guidance))
        }
        if status.contains(.accessibilityMissing) {
            shown.append(.init(label: "只能看",
                               hint: "主机缺少辅助功能权限，连接后只能看，不能操作。请在 Mac mini 上授权辅助功能。"))
        }
        if status.contains(.localUserActive) {
            shown.append(.init(label: "有人在用", hint: "最近 2 分钟有人在 Mac mini 上用过键盘或鼠标，连接前最好先说一声。"))
        }
        return shown
    }
}
