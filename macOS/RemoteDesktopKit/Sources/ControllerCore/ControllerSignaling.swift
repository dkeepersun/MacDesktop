import Foundation
import RemoteCore

public enum ServerConnectionStatus: Equatable, Sendable {
    case reconnecting
    case connected(String)
    case failed(ServerConnectionFailure)

    public enum Tone: Sendable {
        case connected, connecting, failed
    }

    /// The main window's top row (DKS-543). While the controller tries again by itself it says so, with the last
    /// failure, rather than reading as if it had given up.
    public var mainWindowRow: (tone: Tone, text: String) {
        switch self {
        case let .connected(host): (.connected, "已连接 Go 服务（\(host)）")
        case .reconnecting: (.connecting, "正在重新连接 Go 服务…")
        case let .failed(failure) where failure.retriesAutomatically:
            (.connecting, "正在重新连接 Go 服务…（上次：\(failure.localizedDescription)）")
        case let .failed(failure) where failure.needsAppUpdate:
            (.failed, "\(failure.startupTitle)：\(failure.localizedDescription)")
        case let .failed(failure): (.failed, "连不上 Go 服务：\(failure.localizedDescription)")
        }
    }
}

public enum ServerConnectionFailure: LocalizedError, Equatable {
    case invalidAddress
    /// The Go service could not be reached, or closed the connection itself (DKS-541, DKS-577): the host sorts
    /// the same errors the same way.
    case network(GoServiceNetworkFailure)
    case replaced, deviceRemoved, credentialRejected
    /// Not signed in: the Go service registers only signed-in devices (D-10).
    case accountRequired
    /// A Go service that predates accounts refused the registration with the device credential.
    case accountsUnsupported
    /// Signed out of the account: offline until the next sign-in.
    case signedOut
    case upgradeRequired(minimumAppVersion: String?)
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: "Go 服务地址无效"
        case let .network(kind): kind.reason
        case .replaced: "控制端已在另一处连接"
        case .deviceRemoved: "设备已被管理员移除"
        case .credentialRejected: "登录已失效，请重新登录"
        case .accountRequired: "需要登录账号"
        case .accountsUnsupported: "Go 服务不支持账号登录，请升级 Go 服务"
        case .signedOut: "已退出登录，登录账号后重新连接"
        case let .upgradeRequired(minimumAppVersion): SignalingExit.upgradePrompt(minimumAppVersion: minimumAppVersion)
        case let .other(reason): reason
        }
    }

    /// The heading of the sign-in window when registering failed (DKS-509): the Go service could not be reached, or
    /// it answered and refused (an outdated App or Go service, a certificate it cannot trust, a refused credential
    /// or signaling message). A Go service that failed itself (1011) counts as not reached.
    public var startupTitle: String {
        switch self {
        case .network(.certificate), .network(.signalingRefused), .replaced, .deviceRemoved,
             .credentialRejected, .accountRequired, .accountsUnsupported, .signedOut:
            "Go 服务拒绝了登录"
        case .invalidAddress, .network, .other: "连不上 Go 服务"
        // What to do comes first: 「检查更新…」 is the sign-in window's default button (DKS-543).
        case .upgradeRequired: "需要更新控制端"
        }
    }

    /// What the sign-in window says when registering failed (DKS-509). Below 「连不上 Go 服务」 a failure of this Mac's
    /// network says only what to check and that the controller keeps trying, not the title again (DKS-543); when
    /// the Go service itself refused or failed, it says what to do instead (DKS-577).
    public var startupExplanation: String {
        switch self {
        case let .network(kind) where kind.isThisMacsNetwork:
            "请检查本机网络（\(kind.reason)）。控制端会自动重试。"
        case let .network(kind): kind.goServiceSideExplanation ?? localizedDescription
        case .upgradeRequired: "控制端版本过低，\(localizedDescription)"
        default: localizedDescription
        }
    }

    /// The controller registers again by itself after this failure, every few seconds. The others wait for the
    /// user: a new sign-in, another address, an update of the App or the Go service, or 「重试」. A rejected credential
    /// needs a new sign-in (D-09), not another attempt with it.
    public var retriesAutomatically: Bool {
        switch self {
        case .network, .deviceRemoved, .other: true
        case .invalidAddress, .replaced, .credentialRejected, .accountRequired, .accountsUnsupported, .signedOut,
             .upgradeRequired: false
        }
    }

    /// The Go service refuses this version of the controller: only an update helps.
    public var needsAppUpdate: Bool {
        if case .upgradeRequired = self { true } else { false }
    }

    init(_ error: any Error) {
        switch error as? SignalingExit {
        // `4003` comes from a Go service that predates D-10 and wants the access key.
        case .accessDenied: self = .accountsUnsupported
        case .accountRequired: self = .accountRequired
        case .replaced: self = .replaced
        case .deviceRemoved: self = .deviceRemoved
        case .credentialRejected: self = .credentialRejected
        case let .upgradeRequired(minimumAppVersion): self = .upgradeRequired(minimumAppVersion: minimumAppVersion)
        // The system's wording goes to the log only (DKS-541).
        case nil: self = .network(GoServiceNetworkFailure(error))
        }
    }

    /// What a refused registration means, given whether it carried a device credential. Without one, a Go
    /// service that predates D-10 asks for the access key (`4003`), or refuses it with `4007` for an installation
    /// that signed in before: either way the controller signs in.
    func interpreted(registeredWithCredential withCredential: Bool) -> Self {
        switch self {
        case .credentialRejected where !withCredential, .accountsUnsupported where !withCredential: .accountRequired
        default: self
        }
    }

}

public enum ControllerSignaling {
    public static func registration(
        name: String, installationID: String, deviceCredential: String? = nil, sessionResume: SessionResume = .init()
    ) -> SignalingMessage {
        SignalingMessage(.registerController(name: name, installationID: installationID),
                         sessionResume: sessionResume, deviceCredential: deviceCredential)
    }
}

/// Which window the controller shows (DKS-509). It opens in the sign-in window and shows the main window only
/// after it registered with the Go service with its device credential.
public enum ControllerStartupPhase: Equatable, Sendable {
    /// No device credential: the sign-in window asks for the email and password.
    case signIn
    /// Registering with the device credential: the sign-in window shows 「正在连接 Go 服务…」.
    case connecting
    /// The registration with the device credential failed before the main window opened: the sign-in window
    /// shows why, with 「重试」 and 「修改 Go 服务地址」. The controller keeps trying by itself where that can help.
    case failed(ServerConnectionFailure)
    /// Registered: the main window. Losing the network later keeps it; only a rejected credential (`4007`),
    /// signing out or another Go service address returns to the sign-in window.
    case ready

    /// The one of the two windows that may be on screen; the other closes, whatever opened it.
    public var window: ControllerWindow { self == .ready ? .main : .signIn }
}

/// The controller's sign-in window and main window (DKS-509). Exactly one of them belongs on screen.
public enum ControllerWindow: Sendable {
    case signIn, main
}
