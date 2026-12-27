import RemoteCore

/// A short label next to a host card's online state, and what to do about it (DKS-276). Most are hints before
/// connecting. A host missing a required permission refuses new sessions.
public struct HostCardStatus: Equatable, Sendable {
    public let label: String
    /// The SF Symbol before the label, so it does not rest on its colour alone (DKS-548 I2).
    public let symbol: String
    /// One short sentence, the only one the card shows (DKS-543).
    public let summary: String
    /// Everything there is to say, in the card's 「详情」 popover.
    public let hint: String
    /// 「连接」 is disabled: the host refuses every session for now (DKS-504).
    public let blocksConnecting: Bool

    /// The labels a card can show besides `inUseLabel(by:)`'s, where the screenshot tests find them too (DKS-592).
    public enum Label: String, CaseIterable, Sendable {
        case updating = "正在更新", noPicture = "无法显示画面", screenLocked = "已锁屏", accessibilityMissing = "缺少授权"
        case localUserActive = "有人在用"
    }

    /// After the name of the controller whose session the host is in.
    public static let inUseSuffix = " 正在使用"

    public static func inUseLabel(by name: String) -> String { name + inUseSuffix }

    init(label: String, symbol: String, summary: String, hint: String, blocksConnecting: Bool = false) {
        self.label = label
        self.symbol = symbol
        self.summary = summary
        self.hint = hint
        self.blocksConnecting = blocksConnecting
    }
}

extension Device {
    /// What the host reported, the one that matters most first. Empty for offline hosts, hosts with nothing to
    /// report, and the session the viewing controller itself has with the host.
    func cardStatus(viewedBy installationID: String) -> [HostCardStatus] {
        guard role == .host, online else { return [] }
        typealias Label = HostCardStatus.Label
        var shown: [HostCardStatus] = []
        if status.contains(.updating) {
            shown.append(.init(label: Label.updating.rawValue, symbol: "arrow.triangle.2.circlepath", summary: "几十秒后自动重新上线。",
                               hint: "主机正在安装更新，几十秒后自动重新上线，之后再连接。", blocksConnecting: true))
        }
        // The host's own report decides whether a session is on; inUseBy only names its controller.
        if status.contains(.inSession), let inUseBy, inUseBy.installationID != installationID {
            shown.append(.init(label: HostCardStatus.inUseLabel(by: inUseBy.name), symbol: "person.fill",
                               summary: "等当前会话结束后再连接。",
                               hint: "主机同时只接受一个控制端，等当前会话结束后再连接。"))
        }
        if status.contains(.screenRecordingMissing) {
            shown.append(.init(label: Label.noPicture.rawValue, symbol: "rectangle.slash", summary: "主机屏幕录制不可用。",
                               hint: "主机屏幕录制不可用。请检查屏幕录制授权，若已授权，请重启主机。"))
        }
        if status.contains(.screenLocked) {
            shown.append(.init(label: Label.screenLocked.rawValue, symbol: "lock.fill", summary: "要有人在 Mac mini 上解锁。",
                               hint: HostCaptureInterruption.screenLocked.fullGuidance))
        }
        if status.contains(.accessibilityMissing) {
            shown.append(.init(label: Label.accessibilityMissing.rawValue, symbol: "exclamationmark.shield",
                               summary: "辅助功能授权前无法连接。",
                               hint: "主机缺少辅助功能权限，授权前无法连接。请在 Mac mini 上打开主机窗口授权。"))
        }
        if status.contains(.localUserActive) {
            shown.append(.init(label: Label.localUserActive.rawValue, symbol: "hand.raised.fill", summary: "连接前最好先说一声。",
                               hint: "最近 2 分钟有人在 Mac mini 上用过键盘或鼠标，连接前最好先说一声。"))
        }
        return shown
    }
}
