import Foundation

/// Why the host is not sending new pictures of the shared display, although the session continues.
public enum HostCaptureInterruption: String, Codable, CaseIterable, Sendable {
    /// Screen recording was revoked, or macOS is waiting for someone on the Mac mini to confirm it again.
    case screenRecordingRevoked
    /// Screen recording was granted again, but macOS only applies it after the host restarts.
    case screenRecordingNeedsRestart
    /// ScreenCaptureKit stopped the stream or could not start it.
    case captureFailed
    case displayDisconnected
    case screenLocked
    /// Capture runs but delivers no frames, even after waking the display and restarting capture once.
    case noFrames
    /// A reason this build does not know, such as one a newer host sends.
    case other

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }

    public var title: String {
        switch self {
        case .screenRecordingRevoked: "Mac mini 上需要重新确认屏幕录制授权"
        case .screenRecordingNeedsRestart: "Mac mini 上的屏幕录制授权要重启主机才生效"
        case .captureFailed: "Mac mini 的画面采集出错"
        case .displayDisconnected: "Mac mini 的共享显示器已断开"
        case .screenLocked: "Mac mini 已锁屏"
        case .noFrames: "Mac mini 没有送出新画面"
        case .other: "Mac mini 暂时没有画面"
        }
    }

    /// What to do now, in at most two sentences: the session window shows it over the picture (DKS-543).
    public var guidance: String {
        switch self {
        case .screenRecordingRevoked:
            "请在 Mac mini 上点「允许」，或在「系统设置 > 隐私与安全性 > 录屏与系统录音」里打开「MacDesktop Host」。授权恢复后画面自动恢复。"
        case .screenRecordingNeedsRestart:
            "请在 Mac mini 上重启主机（菜单栏「设置主机」里的「重启主机」），然后从控制端重新连接。"
        case .captureFailed:
            "主机会自动重试。一直没有画面时，请在 Mac mini 上重启主机。"
        case .displayDisconnected:
            "请接回 Mac mini 的显示器或显示器转接头，接回后画面自动恢复。"
        case .screenLocked:
            "锁屏时主机拿不到画面，远程也无法解锁。有人在 Mac mini 上解锁后，画面自动恢复。"
        case .noFrames:
            "主机已唤醒显示器并重启采集，仍然没有画面。请检查 Mac mini 的显示器或转接头，有新画面时自动恢复。"
        case .other:
            "主机报告了这个版本不认识的原因。请把控制端升级到最新版本。"
        }
    }

    /// How to keep it from happening again, behind 「如何避免自动锁屏」 in the session window and in a host card's
    /// 「详情」 (DKS-543); nil when there is nothing to set up. The host window's step 「不自动锁屏」 opens the same
    /// settings.
    public var prevention: String? {
        guard self == .screenLocked else { return nil }
        return "为免无人值守的 Mac mini 被锁住，请在它的「系统设置 › 锁屏」里把「屏幕保护程序启动或显示器关闭后需要密码」设为「永不」，"
            + "并关掉自动锁屏（「不活跃时启动屏幕保护程序」也设为「永不」）。主机窗口的「不自动锁屏」一步可以直接打开这些设置。"
    }

    /// What to do now and how to avoid it next time, where there is room for both.
    public var fullGuidance: String { guidance + (prevention ?? "") }
}

/// A change of the shared display that someone made on the Mac mini, which the host follows without ending
/// the session (DKS-272).
public enum HostDisplayChange: String, Codable, Sendable {
    /// The shared display's resolution or scaling changed.
    case resolution
    /// The host now shares another display, for example after the shared one was unplugged.
    case display
    /// A change this build does not know, from a newer host.
    case other

    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }

    public var title: String {
        switch self {
        case .resolution: "Mac mini 的分辨率已改变"
        case .display: "Mac mini 的显示器已切换"
        case .other: "Mac mini 的显示器有变化"
        }
    }
}

/// The host's capture state, sent on the input channel when it changes and when the channel opens.
///
/// A missing `interruption` means capture works again. A controller that predates this message
/// drops it like any other unknown input-channel message. `displayChange` is set while the host restarts
/// capture for a display changed on the Mac mini; controllers that predate it ignore the field.
public struct HostCaptureStatus: Codable, Equatable, Sendable {
    private enum Kind: String, Codable { case hostCaptureStatus }
    package static let maxFrameBytes = 256
    private var type = Kind.hostCaptureStatus
    public let interruption: HostCaptureInterruption?
    public let displayChange: HostDisplayChange?

    public init(interruption: HostCaptureInterruption?, displayChange: HostDisplayChange? = nil) {
        self.interruption = interruption
        self.displayChange = displayChange
    }
}
