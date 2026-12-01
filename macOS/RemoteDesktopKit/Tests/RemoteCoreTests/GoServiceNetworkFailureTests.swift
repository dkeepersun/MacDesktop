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
    (NWError.tls(errSSLPeerProtocolVersion), .tlsHandshake),
    (URLError(.secureConnectionFailed), .tlsHandshake),
    (NWError.posix(.ECONNRESET), .interrupted),
    (NWError.posix(.ENETUNREACH), .interrupted),
    (NWError.posix(.ENETDOWN), .interrupted),
    (URLError(.networkConnectionLost), .interrupted),
    (URLError(.notConnectedToInternet), .interrupted),
    (CancellationError(), .interrupted),
    // Rare ones the review of DKS-541 found (DKS-577).
    (NWError.posix(.EADDRNOTAVAIL), .interrupted),
    (NWError.posix(.ECANCELED), .interrupted),
    (URLError(.dataNotAllowed), .interrupted),
    (URLError(.cannotLoadFromNetwork), .interrupted),
    // The Go service closed the connection itself: sorted by the close code, not its English close reason.
    (SignalingCloseError(reason: "invalid signaling message", code: .protocolCode(.policyViolation)), .signalingRefused),
    (SignalingCloseError(reason: "", code: .protocolCode(.policyViolation)), .signalingRefused),
    (SignalingCloseError(reason: "could not save device registration", code: .protocolCode(.internalServerError)),
     .serviceError),
    (SignalingCloseError(reason: "unsupported data", code: .protocolCode(.unsupportedData)), .other),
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
    (.tlsHandshake, "TLS 握手失败"),
    (.interrupted, "网络连接已中断"),
    (.signalingRefused, "Go 服务拒绝信令"),
    (.serviceError, "Go 服务内部错误"),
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

/// DKS-577: only the network between this Mac and the Go service gets 「请检查本机网络」; when the Go service itself
/// refused or failed, the advice says what to do instead.
@Test(arguments: GoServiceNetworkFailure.allCases)
func onlyTheGoServicesOwnFailuresGetAdviceOtherThanCheckingTheNetwork(kind: GoServiceNetworkFailure) {
    switch kind {
    case .signalingRefused, .serviceError:
        #expect(kind.goServiceSideExplanation?.hasPrefix(kind.reason) == true)
        #expect(!kind.isThisMacsNetwork)
    case .timeout, .addressResolution, .connectionRefused, .interrupted:
        #expect(kind.goServiceSideExplanation == nil)
        #expect(kind.isThisMacsNetwork)
    case .certificate, .tlsHandshake, .other:
        #expect(kind.goServiceSideExplanation == nil)
        #expect(!kind.isThisMacsNetwork)
    }
    #expect(GoServiceNetworkFailure(reason: kind.reason) == kind, "each kind has its own words")
}
