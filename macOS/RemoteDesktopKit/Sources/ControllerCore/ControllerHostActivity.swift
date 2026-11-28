import Foundation

public struct ControllerHostActivity: Codable {
    public internal(set) var lastSeenOnline: Date?
    public internal(set) var lastConnected: Date?

    public func statusLabel(online: Bool, at date: Date) -> String {
        if online { return "在线" }
        guard let lastSeenOnline else { return "离线 · 未记录上次在线" }

        let elapsed = date.timeIntervalSince(lastSeenOnline)
        let age: String
        switch elapsed {
        case ..<60: age = "不到 1 分钟前"
        case ..<3_600: age = "\(Int(elapsed / 60)) 分钟前"
        case ..<86_400: age = "\(Int(elapsed / 3_600)) 小时前"
        default: age = lastSeenOnline.formatted(date: .abbreviated, time: .shortened)
        }
        return "离线 · 上次在线 \(age)"
    }
}
