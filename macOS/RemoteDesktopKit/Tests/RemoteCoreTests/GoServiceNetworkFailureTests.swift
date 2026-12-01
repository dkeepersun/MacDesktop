import Foundation
import Network
import RemoteCore
import Security
import Testing

// DKS-541: a failed connection to the Go service shows its kind in Chinese; the system's wording stays in the log.

@Test(arguments: [
    (NWError.posix(.ETIMEDOUT) as any Error, GoServiceNetworkFailure.timeout),
    (URLError(.timedOut), .timeout),
    (NWError.dns(-65554), .addressResolution),
    (URLError(.cannotFindHost), .addressResolution),
    (URLError(.dnsLookupFailed), .addressResolution),
    (NWError.posix(.ECONNREFUSED), .connectionRefused),
    (URLError(.cannotConnectToHost), .connectionRefused),
    (NWError.tls(errSSLUnknownRootCert), .certificate),
    (NWError.tls(errSSLHostNameMismatch), .certificate),
    (NWError.tls(errSecCertificateExpired), .certificate),
    (URLError(.serverCertificateUntrusted), .certificate),
    (URLError(.serverCertificateHasBadDate), .certificate),
    (NWError.tls(errSSLPeerProtocolVersion), .tlsHandshake(errSSLPeerProtocolVersion)),
    (URLError(.secureConnectionFailed), .tlsHandshake(nil)),
    (NWError.posix(.ECONNRESET), .interrupted),
    (NWError.posix(.ENETUNREACH), .interrupted),
    (NWError.posix(.ENETDOWN), .interrupted),
    (URLError(.networkConnectionLost), .interrupted),
    (URLError(.notConnectedToInternet), .interrupted),
    (CancellationError(), .interrupted),
    (NWError.posix(.EACCES), .other),
    (URLError(.badServerResponse), .other),
    (CocoaError(.fileNoSuchFile), .other),
])
func networkErrorsAreSortedByKind(error: any Error, kind: GoServiceNetworkFailure) {
    #expect(GoServiceNetworkFailure(error) == kind)
}

@Test(arguments: [
    (GoServiceNetworkFailure.timeout, "连接超时"),
    (.addressResolution, "地址解析失败"),
    (.connectionRefused, "Go 服务拒绝连接"),
    (.certificate, "证书验证失败"),
    (.tlsHandshake(errSSLPeerProtocolVersion), "TLS 握手失败"),
    (.tlsHandshake(nil), "TLS 握手失败"),
    (.interrupted, "网络连接已中断"),
    (.other, "未知网络错误"),
])
func eachKindHasAChineseReason(kind: GoServiceNetworkFailure, reason: String) {
    #expect(kind.reason == reason)
}

/// The system's own wording, such as `The operation couldn’t be completed. (Network.NWError error 60 - …)`, never
/// reaches the user.
@Test(arguments: [
    NWError.posix(.ETIMEDOUT) as any Error, NWError.dns(-65554), NWError.tls(errSSLPeerProtocolVersion),
    NWError.posix(.EACCES), URLError(.badServerResponse),
])
func theReasonNeverCarriesTheSystemsWordingOrErrorCode(error: any Error) {
    let reason = GoServiceNetworkFailure(error).reason
    #expect(!reason.contains(error.localizedDescription))
    let showsAnErrorCode = reason.contains(where: \.isNumber)
    #expect(!showsAnErrorCode)
    #expect(!reason.contains("Error") && !reason.contains("error"))
}
