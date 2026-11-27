import Foundation
import RemoteCore

public enum HostMenuIcon: Equatable {
    case idle, connecting, active, error

    init(state: SessionState) {
        self = switch state {
        case .idle, .disconnected(.peerEnded), .disconnected(.controllerDisconnected), .disconnected(.hostDisconnected):
            .idle
        case .connecting: .connecting
        case .direct, .relay: .active
        case .disconnected: .error
        }
    }
}

public struct HostMenuStatus {
    public enum Action: Equatable {
        case retryGoService, openSettings, openPermissions, dismissSessionError
    }

    public struct Row {
        public let detail: String
        public let action: Action?

        init(_ detail: String, action: Action? = nil) {
            self.detail = detail
            self.action = action
        }
    }

    public let goService: Row
    public let permissions: Row
    public let session: Row
}

extension HostGoServiceConnectionState {
    var menuRow: HostMenuStatus.Row {
        switch self {
        case .connecting: .init("正在连接", action: .retryGoService)
        case .connected: .init("已连接")
        case .reconnecting(let reason): .init("正在重连 · \(reason)", action: .retryGoService)
        case .unavailable(let reason): .init("连不上 · \(reason)", action: .retryGoService)
        case .accessDenied: .init("连不上 · \(Self.invalidAccessKey)", action: .openSettings)
        }
    }
}

extension HostPermissions {
    func menuRow(notification: PermissionStatus) -> HostMenuStatus.Row {
        var problems: [String] = []
        switch screenRecording {
        case .missing: problems.append("屏幕录制未授权")
        case .checking: problems.append("正在检测屏幕录制")
        case .needsRestart: problems.append("屏幕录制需重启生效")
        case .available: break
        }
        if !accessibility { problems.append("辅助功能未授权") }
        if notification == .disabled { problems.append("通知未授权") }
        if notification == .checking { problems.append("正在检测通知") }
        if problems.isEmpty { return .init("全部正常") }
        return .init(problems.joined(separator: "、"), action: .openPermissions)
    }
}

extension SessionState {
    func hostMenuRow(controller: String?, elapsed: Duration) -> HostMenuStatus.Row {
        switch HostMenuIcon(state: self) {
        case .idle:
            return .init(self == .idle ? "空闲" : "空闲 · \(label)")
        case .connecting:
            return .init("\(controller ?? "未知控制端") · \(label)")
        case .active:
            let time = elapsed.formatted(.time(pattern: .hourMinuteSecond).locale(Locale(identifier: "zh-Hans-CN")))
            return .init("\(controller ?? "未知控制端") · \(label) · 已连接 \(time)")
        case .error:
            let action: HostMenuStatus.Action = switch self {
            case .disconnected(.hostPermissionsMissing), .disconnected(.hostAccessibilityMissing),
                 .disconnected(.hostScreenRecordingMissing): .openPermissions
            default: .dismissSessionError
            }
            return .init(label, action: action)
        }
    }
}
