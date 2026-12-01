import Foundation
import Network
import Security

/// Why a device could not reach the Go service, by kind (DKS-541). Both apps show the user only `reason`, in
/// Chinese; the system's own description, in English and with its error code, belongs in the diagnostic log.
public enum GoServiceNetworkFailure: Equatable, Sendable, CaseIterable {
    case timeout
    case addressResolution
    case connectionRefused
    case certificate
    /// The TLS handshake failed for something other than the certificate.
    case tlsHandshake
    /// The connection or this Mac's network went away.
    case interrupted
    /// The Go service closed the connection with 1008: it refused a signaling message (DKS-577).
    case signalingRefused
    /// The Go service closed the connection with 1011: it failed itself, for example saving the registration.
    case serviceError
    /// Not a network error this build knows.
    case other

    public init(_ error: any Error) {
        switch error {
        case is CancellationError: self = .interrupted
        case let error as NWError: self = Self(error)
        case let error as URLError: self = Self(error)
        case let error as SignalingCloseError: self = Self(error)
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
        case .signalingRefused: "Go 服务拒绝信令"
        case .serviceError: "Go 服务内部错误"
        case .other: "未知网络错误"
        }
    }

    /// The reason and what to do, when the Go service itself refused or failed and 「请检查本机网络」 would send
    /// the user the wrong way (DKS-577); `nil` for the other kinds. Both Apps show it, without a full stop.
    public var goServiceSideExplanation: String? {
        switch self {
        case .signalingRefused: "\(reason)，请联系管理员确认 Go 服务和 App 都是最新版本"
        case .serviceError: "\(reason)，请稍后重试；一直这样时请联系管理员"
        default: nil
        }
    }

    /// The network between this Mac and the Go service failed: 「请检查本机网络」 is the right advice (DKS-273).
    public var isThisMacsNetwork: Bool {
        switch self {
        case .addressResolution, .connectionRefused, .timeout, .interrupted: true
        case .certificate, .tlsHandshake, .signalingRefused, .serviceError, .other: false
        }
    }

    /// The kind whose `reason` this is, for a status that kept only the words.
    public init?(reason: String) {
        guard let kind = Self.allCases.first(where: { $0.reason == reason }) else { return nil }
        self = kind
    }

    private init(_ error: SignalingCloseError) {
        switch error.code {
        case .protocolCode(.policyViolation): self = .signalingRefused
        case .protocolCode(.internalServerError): self = .serviceError
        default: self = .other
        }
    }

    private init(_ error: NWError) {
        switch error {
        case .dns: self = .addressResolution
        case let .tls(status): self = Self.isCertificate(status) ? .certificate : .tlsHandshake
        case let .posix(code):
            switch code {
            case .ETIMEDOUT: self = .timeout
            case .ECONNREFUSED: self = .connectionRefused
            // EADDRNOTAVAIL: the local address went away while this Mac switched networks; ECANCELED: the
            // connection was cancelled, like `CancellationError`.
            case .ECONNRESET, .ECONNABORTED, .ENETDOWN, .ENETUNREACH, .ENETRESET, .EHOSTDOWN, .EHOSTUNREACH,
                 .ENOTCONN, .EPIPE, .EADDRNOTAVAIL, .ECANCELED: self = .interrupted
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
        case .secureConnectionFailed: self = .tlsHandshake
        // dataNotAllowed: this App may not use cellular data; cannotLoadFromNetwork: the network went away.
        case .networkConnectionLost, .notConnectedToInternet, .cancelled, .dataNotAllowed, .cannotLoadFromNetwork:
            self = .interrupted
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
