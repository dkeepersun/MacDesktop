import Foundation

/// What the host did with the controller's request to match its full screen (DKS-269).
public struct HostDisplayMatch: Codable, Equatable, Sendable {
    public enum Result: String, Codable, Sendable {
        /// The shared display now runs the mode in `width`, `height` and `hiDPI`.
        case switched
        /// The shared display's own mode already has the controller's shape.
        case alreadyMatching
        /// No mode of the shared display is within 3 % of the controller's shape.
        case noSuitableMode
        /// macOS refused the switch, or the shared display went away.
        case switchFailed
        /// Someone changed the shared display on the Mac mini during the session; their choice stays (DKS-272).
        case changedOnHost
        /// A result this build does not know, from a newer host.
        case other

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }

    public let result: Result
    /// The mode's size in points.
    public let width: Int?
    public let height: Int?
    public let hiDPI: Bool?

    public init(_ result: Result, width: Int? = nil, height: Int? = nil, hiDPI: Bool? = nil) {
        self.result = result
        self.width = width
        self.height = height
        self.hiDPI = hiDPI
    }

    package var label: String {
        switch result {
        case .switched:
            guard let width, let height else { return "已切换" }
            return "已切换到 \(width)×\(height)" + (hiDPI == true ? "（HiDPI）" : "")
        case .alreadyMatching: return "主机分辨率已匹配"
        case .noSuitableMode: return "共享显示器没有宽高比相差 3% 以内的模式，保持原分辨率"
        case .switchFailed: return "切换失败，保持原分辨率"
        case .changedOnHost: return "Mac mini 上改了显示器设置，保留它的选择"
        case .other: return "未知"
        }
    }
}
