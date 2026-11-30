import Foundation
import Network
import RemoteCore
import Security

public enum ServerConnectionStatus: Equatable {
    case reconnecting
    case connected(String)
    case failed(ServerConnectionFailure)
}

public enum ServerConnectionFailure: LocalizedError, Equatable {
    case invalidAddress, addressResolution, certificate
    case connectionRefused, timeout, interrupted, replaced, deviceRemoved, credentialRejected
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
        case .addressResolution: "地址解析失败"
        case .certificate: "证书验证失败"
        case .connectionRefused: "Go 服务拒绝连接"
        case .timeout: "连接超时"
        case .interrupted: "网络连接已中断"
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
    /// it answered and refused (an outdated App or Go service, a certificate it cannot trust, a refused credential).
    public var startupTitle: String {
        switch self {
        case .invalidAddress, .addressResolution, .connectionRefused, .timeout, .interrupted, .other: "连不上 Go 服务"
        case .certificate, .replaced, .deviceRemoved, .credentialRejected, .accountRequired, .accountsUnsupported,
             .signedOut, .upgradeRequired: "Go 服务拒绝了登录"
        }
    }

    /// What the sign-in window says when registering failed (DKS-509). Network failures use the wording of a
    /// session that lost the Go service (DKS-273), so the user knows to check this Mac's network.
    public var startupExplanation: String {
        switch self {
        case .addressResolution, .connectionRefused, .timeout, .interrupted:
            "连不上 Go 服务，请检查本机网络（\(localizedDescription)）"
        case .upgradeRequired: "控制端版本过低，\(localizedDescription)"
        default: localizedDescription
        }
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
        case nil:
            switch error as? NWError {
            case .dns: self = .addressResolution
            case let .tls(status): self = Self.tlsFailure(for: status)
            case .posix(.ECONNREFUSED): self = .connectionRefused
            case .posix(.ETIMEDOUT): self = .timeout
            default: self = error is CancellationError ? .interrupted : .other(error.localizedDescription)
            }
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

    private static func tlsFailure(for status: OSStatus) -> Self {
        switch status {
        case errSSLXCertChainInvalid, errSSLBadCert, errSSLUnknownRootCert, errSSLNoRootCert,
             errSSLCertExpired, errSSLCertNotYetValid, errSSLHostNameMismatch, errSSLBadCertificateStatusResponse,
             errSSLPeerBadCert, errSSLPeerUnsupportedCert, errSSLPeerCertRevoked, errSSLPeerCertExpired,
             errSSLPeerCertUnknown, errSSLPeerUnknownCA, errSSLCertificateRequired, errSSLClientCertRequested,
             errSSLATSLeafCertificateHashAlgorithmViolation, errSSLATSCertificateHashAlgorithmViolation,
             errSSLATSCertificateTrustViolation,
             errSecCreateChainFailed, errSecHostNameMismatch, errSecInvalidRoot, errSecNotTrusted,
             errSecCertificateExpired, errSecCertificateNotValidYet, errSecCertificateRevoked:
            return .certificate
        default:
            return .other("TLS 握手失败（错误码 \(status)）")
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
