import AppKit
import Foundation
import Observation

/// Reads, without changing it, whether macOS asks for a password after the display turns off or the screen saver
/// starts.
///
/// A locked Mac mini gives the host no picture, and nobody can unlock it from the controller.
@MainActor @Observable public final class HostScreenLockSetting {
    private enum State: Equatable {
        case unknown, off, immediate
        case after(seconds: Int)
    }

    private static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension")!
    private static let consequence = "Mac mini 锁屏后控制端看不到画面，也无法远程解锁。"
    private static let instructions =
        "请在「锁屏」里把「屏幕保护程序启动或显示器关闭后需要密码」设为「永不」，并关掉自动锁屏（「不活跃时启动屏幕保护程序」也设为「永不」）。"
    private let readStatus: @MainActor () async -> String?
    private let open: @MainActor (URL) -> Void
    private var state = State.unknown
    @ObservationIgnored private var isReading = false

    public var isOff: Bool { state == .off }

    public var detail: String {
        if state == .off { return "显示器关闭或屏幕保护程序启动后不需要密码，Mac mini 不会自动锁屏。" }
        let summary = switch state {
        case .off, .unknown: "读不到锁屏设置。"
        case .immediate: "显示器关闭或屏幕保护程序启动后立即需要密码。"
        case .after(let seconds):
            "显示器关闭或屏幕保护程序启动 \(seconds.isMultiple(of: 60) ? "\(seconds / 60) 分钟" : "\(seconds) 秒")后需要密码。"
        }
        return summary + Self.consequence + Self.instructions
    }

    public var settingsButtonTitle: String? { isOff ? nil : "打开锁屏设置" }

    /// Reads the setting with `sysadminctl -screenLock status`, which needs no password and changes nothing.
    public convenience init() {
        self.init(readStatus: Self.readSystemStatus, openSettings: { NSWorkspace.shared.open($0) })
    }

    init(readStatus: @escaping @MainActor () async -> String?, openSettings: @escaping @MainActor (URL) -> Void) {
        self.readStatus = readStatus
        open = openSettings
    }

    /// Skips the read while the previous one is still running.
    public func refresh() async {
        guard !isReading else { return }
        isReading = true
        defer { isReading = false }
        state = Self.state(from: await readStatus())
    }

    public func openSettings() {
        open(Self.settingsURL)
    }

    private static func state(from output: String?) -> State {
        guard let output else { return .unknown }
        if output.contains("screenLock is off") { return .off }
        if output.contains("screenLock delay is immediate") { return .immediate }
        if let match = output.firstMatch(of: /screenLock delay is (\d+) seconds/), let seconds = Int(match.1) {
            return .after(seconds: seconds)
        }
        return .unknown
    }

    nonisolated private static func readSystemStatus() async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysadminctl")
            process.arguments = ["-screenLock", "status"]
            // sysadminctl logs the status to standard error.
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            process.terminationHandler = { _ in
                let data = output.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: String(data: data, encoding: .utf8))
            }
            do { try process.run() } catch { continuation.resume(returning: nil) }
        }
    }
}
