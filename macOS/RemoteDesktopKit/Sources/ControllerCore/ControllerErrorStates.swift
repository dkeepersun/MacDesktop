// What the controller's windows show when something went wrong or there is nothing to show, and what the user can
// do next (DKS-543).

/// The session window once its session is over: a title, what to do next, and the buttons. 「关闭窗口」 is always
/// there; 「重新连接」 asks the same host again in the same window.
public struct SessionEndScreen: Equatable, Sendable {
    public enum Reconnect: Equatable, Sendable {
        case available
        /// Shown but disabled; `detail` says when it works again.
        case unavailable
    }

    public enum Action: Equatable, Sendable {
        case reconnect, closeWindow
    }

    public let title: String
    /// What to do next, under the title.
    public let detail: String?
    /// 「重新连接」; nil when only 「关闭窗口」 helps, as long as the host lacks a permission.
    public let reconnect: Reconnect?

    /// The button Return presses: 「重新连接」 while it works, otherwise 「关闭窗口」.
    public var defaultAction: Action { reconnect == .available ? .reconnect : .closeWindow }
}

/// What the main window shows instead of host cards.
public enum HostListEmptyState: Equatable, Sendable {
    /// The Go service sent the account's host list, and it is empty: the window explains how to add a host.
    case noHosts
    /// Waiting for the Go service to connect and send a host list.
    case waitingForGoService
    /// The controller stopped retrying. Show the same failure message as the status bar.
    case goServiceUnavailable(String)
}
