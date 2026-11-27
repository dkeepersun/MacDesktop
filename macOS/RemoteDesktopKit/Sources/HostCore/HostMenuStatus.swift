import Foundation
import RemoteCore

let unknownControllerName = "未知控制端"

public enum HostMenuIcon: Equatable {
    case idle, connecting, active, error

    init(state: SessionState, controlBegan: Bool) {
        self = switch state {
        case .idle, .disconnected(.peerEnded), .disconnected(.controllerDisconnected), .disconnected(.hostDisconnected):
            .idle
        case .connecting, .direct, .relay: controlBegan ? .active : .connecting
        case .disconnected: .error
        }
    }
}

public struct HostMenuStatus {
    public enum Action: Equatable {
        case retryGoService, openSettings, openPermissions
        case showSessionRecovery(String)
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

extension HostMenuIcon {
    func sessionRow(state: SessionState, controller: String?, elapsed: Duration) -> HostMenuStatus.Row {
        let controller = controller ?? unknownControllerName
        switch self {
        case .idle:
            return .init(state == .idle ? "空闲" : "空闲 · \(state.label)")
        case .connecting:
            return .init("\(controller) · 连接中")
        case .active:
            let path = state == .connecting ? "" : "\(state.label) · "
            let time = elapsed.formatted(.time(pattern: .hourMinuteSecond).locale(Locale(identifier: "zh-Hans-CN")))
            return .init("\(controller) · \(path)已连接 \(time)")
        case .error:
            if state.active {
                return .init("\(controller) · 输入通道已关闭",
                             action: .showSessionRecovery("画面仍可能在共享。断开会话后，从控制端重新连接。"))
            }
            let action: HostMenuStatus.Action = switch state {
            case .disconnected(.hostPermissionsMissing), .disconnected(.hostAccessibilityMissing),
                 .disconnected(.hostScreenRecordingMissing): .openPermissions
            case .disconnected(.sharedDisplayChanged):
                .showSessionRecovery("确认共享显示器可用后，从控制端重新连接。")
            case .disconnected(.hostBusy):
                .showSessionRecovery("等当前会话结束后，从控制端重新连接。")
            default:
                .showSessionRecovery("检查主机和控制端的网络连接后，从控制端重新连接。")
            }
            return .init(state.label, action: action)
        }
    }
}
