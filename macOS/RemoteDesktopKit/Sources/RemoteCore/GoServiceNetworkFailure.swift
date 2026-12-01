import Foundation
import Network
import Security

/// Why a device could not reach the Go service, by kind (DKS-541). Both apps show the user only `reason`, in
/// Chinese; the system's own description, in English and with its error code, belongs in the diagnostic log.
public enum GoServiceNetworkFailure: Equatable, Sendable {
    case timeout
    case addressResolution
    case connectionRefused
    case certificate
    /// The TLS handshake failed for something other than the certificate. The status is for the log.
    case tlsHandshake(OSStatus?)
    /// The connection or this Mac's network went away.
    case interrupted
    /// Not a network error this build knows.
    case other

    public init(_ error: any Error) {
        switch error {
        case is CancellationError: self = .interrupted
        case let error as NWError: self = Self(error)
        case let error as URLError: self = Self(error)
        default: self = .other
        }
    }

    /// What the user reads: a few words that fit after 「连不上 Go 服务：」 or 「上次：」.
    public var reason: String {
        switch self {
        case .timeout: "连接超时"
        case .addressResolution: "地址解析失败"
        case .connectionRefused: "Go 服务拒绝连接"
        case .certificate: "证书验证失败"
        case .tlsHandshake: "TLS 握手失败"
        case .interrupted: "网络连接已中断"
        case .other: "未知网络错误"
        }
    }

    private init(_ error: NWError) {
        switch error {
        case .dns: self = .addressResolution
        case let .tls(status): self = Self.isCertificate(status) ? .certificate : .tlsHandshake(status)
        case let .posix(code):
            switch code {
            case .ETIMEDOUT: self = .timeout
            case .ECONNREFUSED: self = .connectionRefused
            case .ECONNRESET, .ECONNABORTED, .ENETDOWN, .ENETUNREACH, .ENETRESET, .EHOSTDOWN, .EHOSTUNREACH,
                 .ENOTCONN, .EPIPE: self = .interrupted
            default: self = .other
            }
        default: self = .other
        }
    }

    private init(_ error: URLError) {
        switch error.code {
        case .timedOut: self = .timeout
        case .cannotFindHost, .dnsLookupFailed: self = .addressResolution
        case .cannotConnectToHost: self = .connectionRefused
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
            self = .certificate
        case .secureConnectionFailed: self = .tlsHandshake(nil)
        case .networkConnectionLost, .notConnectedToInternet, .cancelled: self = .interrupted
        default: self = .other
        }
    }

    private static func isCertificate(_ status: OSStatus) -> Bool {
        switch status {
        case errSSLXCertChainInvalid, errSSLBadCert, errSSLUnknownRootCert, errSSLNoRootCert,
             errSSLCertExpired, errSSLCertNotYetValid, errSSLHostNameMismatch, errSSLBadCertificateStatusResponse,
             errSSLPeerBadCert, errSSLPeerUnsupportedCert, errSSLPeerCertRevoked, errSSLPeerCertExpired,
             errSSLPeerCertUnknown, errSSLPeerUnknownCA, errSSLCertificateRequired, errSSLClientCertRequested,
             errSSLATSLeafCertificateHashAlgorithmViolation, errSSLATSCertificateHashAlgorithmViolation,
             errSSLATSCertificateTrustViolation,
             errSecCreateChainFailed, errSecHostNameMismatch, errSecInvalidRoot, errSecNotTrusted,
             errSecCertificateExpired, errSecCertificateNotValidYet, errSecCertificateRevoked:
            true
        default:
            false
        }
    }
}
