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
    /// The share code does not work (DKS-488): unknown, replaced, or its host is gone. The Go service's prompt.
    case shareCodeEnded(String)
    /// The Go service turned the share code away for now, for a reason that is not the code's; it is kept.
    case shareCodeRefused(String)
    /// A Go service that predates share codes took the share-code registration for one without an account.
    case shareCodesUnsupported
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
        case let .shareCodeEnded(reason), let .shareCodeRefused(reason): reason
        case .shareCodesUnsupported: "Go 服务不支持分享码，请升级 Go 服务"
        case let .upgradeRequired(minimumAppVersion): SignalingExit.upgradePrompt(minimumAppVersion: minimumAppVersion)
        case let .other(reason): reason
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
        case let .shareCodeEnded(reason): self = .shareCodeEnded(reason)
        case let .shareCodeRefused(reason): self = .shareCodeRefused(reason)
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

    /// What a refused registration means, given what it carried. Without a device credential, a Go service that
    /// predates D-10 asks for the access key (`4003`), or refuses it with `4007` for an installation that signed in
    /// before: either way the controller signs in. A Go service that predates share codes (DKS-488) ignores the
    /// code and asks to sign in, or for the access key.
    func interpreted(registeredWith authorization: RegistrationAuthorization?) -> Self {
        switch self {
        case .accountRequired where authorization?.shareCode != nil,
             .accountsUnsupported where authorization?.shareCode != nil,
             .credentialRejected where authorization?.shareCode != nil: .shareCodesUnsupported
        case .credentialRejected where authorization == nil, .accountsUnsupported where authorization == nil:
            .accountRequired
        default: self
        }
    }

    /// The registration cannot work again as it was: a new sign-in or share code is needed.
    var needsNewAuthorization: Bool {
        switch self {
        case .accountRequired, .credentialRejected, .signedOut, .shareCodeEnded, .shareCodesUnsupported: true
        default: false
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
        name: String, installationID: String, deviceCredential: String? = nil, shareCode: String? = nil,
        sessionResume: SessionResume = .init()
    ) -> SignalingMessage {
        SignalingMessage(.registerController(name: name, installationID: installationID),
                         sessionResume: sessionResume, deviceCredential: deviceCredential, shareCode: shareCode)
    }

    public static func registration(
        name: String, installationID: String, authorization: RegistrationAuthorization?,
        sessionResume: SessionResume = .init()
    ) -> SignalingMessage {
        registration(name: name, installationID: installationID, deviceCredential: authorization?.deviceCredential,
                     shareCode: authorization?.shareCode, sessionResume: sessionResume)
    }
}

/// What the controller says about the account while it is not signed in.
public enum ControllerSignInNotice: Equatable, Sendable {
    /// Signed out, or its credential was refused: the controller is offline until it signs in again.
    case offline
    /// The controller has not signed in yet, so the Go service does not register it.
    case accountRequired
}
