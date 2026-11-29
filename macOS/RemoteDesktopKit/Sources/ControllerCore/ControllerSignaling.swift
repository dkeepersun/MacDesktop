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
    case invalidAddress, addressResolution, certificate, accessDenied
    case connectionRefused, timeout, interrupted, replaced, deviceRemoved, credentialRejected
    /// The access key was refused (`4007`) because this installation signed in to an account before.
    case accountRequired
    /// A Go service that predates accounts refused the registration with the device credential.
    case accountsUnsupported
    /// Signed out of the account: offline until the next sign-in.
    case signedOut
    case upgradeRequired(minimumAppVersion: String?)
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: "服务器地址无效"
        case .addressResolution: "地址解析失败"
        case .certificate: "证书验证失败"
        case .accessDenied: "访问密钥无效"
        case .connectionRefused: "Go 服务拒绝连接"
        case .timeout: "连接超时"
        case .interrupted: "网络连接已中断"
        case .replaced: "控制端已在另一处连接"
        case .deviceRemoved: "设备已被机主移除"
        case .credentialRejected: "登录已失效，请重新登录"
        case .accountRequired: "这台控制端登录过账号，请重新登录"
        case .accountsUnsupported: "Go 服务不支持账号登录，请升级 Go 服务"
        case .signedOut: "已退出登录，登录账号后重新连接"
        case let .upgradeRequired(minimumAppVersion): SignalingExit.upgradePrompt(minimumAppVersion: minimumAppVersion)
        case let .other(reason): reason
        }
    }

    init(_ error: any Error) {
        switch error as? SignalingExit {
        case .accessDenied: self = .accessDenied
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

    /// What a refused registration means, given whether it carried a device credential.
    func registered(withCredential: Bool) -> Self {
        switch self {
        // The access key was refused because this installation signed in to an account before.
        case .credentialRejected where !withCredential: .accountRequired
        // A Go service that predates accounts ignores the credential and asks for the access key.
        case .accessDenied where withCredential: .accountsUnsupported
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
        name: String, installationID: String, accessKey: String? = nil, deviceCredential: String? = nil,
        sessionResume: SessionResume = .init()
    ) -> SignalingMessage {
        // The Go service ignores the access key next to a credential; leave it out.
        SignalingMessage(.registerController(name: name, installationID: installationID,
                                             accessKey: deviceCredential == nil ? accessKey : nil),
                         sessionResume: sessionResume, deviceCredential: deviceCredential)
    }
}

/// What the controller says about the account while it is not signed in.
public enum ControllerSignInNotice: Equatable, Sendable {
    /// Registering with the access key, so signing in is optional for now.
    case usingAccessKey
    /// Signed out, or its credential was refused: the controller is offline until it signs in again.
    case offline
    /// The access key was refused because this controller signed in to an account before.
    case accountRequired
}
