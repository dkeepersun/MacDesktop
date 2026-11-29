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
        name: String, installationID: String, accessKey: String? = nil, sessionResume: SessionResume = .init()
    ) -> SignalingMessage {
        SignalingMessage(.registerController(name: name, installationID: installationID, accessKey: accessKey),
                         sessionResume: sessionResume)
    }
}
