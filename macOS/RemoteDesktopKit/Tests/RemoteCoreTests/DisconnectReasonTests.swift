import Foundation
import RemoteCore
import Testing

@Test func detailedReasonsTellTheUserWhatToCheck() {
    let labels: [DisconnectReason: String] = [
        .hostOffline: "已断开（Mac mini 已离线，可能已休眠或断网）",
        .serverUnreachable: "已断开（连不上 Go 服务，请检查本机网络）",
        .relayNotConfigured: "已断开（无法建立连接：中继服务器不可用，Go 服务没有配置 TURN）",
        .relayUnreachable: "已断开（无法建立连接：中继服务器不可用，连不上 TURN 服务器）",
        .reconnectTimedOut: "已断开（网络中断，重连超时）",
    ]
    for (reason, label) in labels {
        #expect(SessionState.disconnected(reason).label == label)
        #expect(reason.isInterruption, "\(reason)")
    }
    #expect(DisconnectReason.networkInterrupted.isInterruption)
    #expect(DisconnectReason.networkPathChanged.isInterruption)
    #expect(!DisconnectReason.peerEnded.isInterruption)
    #expect(!DisconnectReason.other.isInterruption)
}

@Test func iceFailureNamesWhetherTheGoServiceIssuedARelay() {
    #expect(DisconnectReason.iceFailed(iceServers: []) == .relayNotConfigured)
    #expect(DisconnectReason.iceFailed(iceServers: [ICEServer(urls: ["stun:relay.example.test:3478"])])
            == .relayNotConfigured)
    #expect(DisconnectReason.iceFailed(iceServers: [
        ICEServer(urls: ["stun:relay.example.test:3478"]),
        ICEServer(urls: ["turns:relay.example.test:5349?transport=tcp"], username: "u", credential: "c"),
    ]) == .relayUnreachable)
    #expect(DisconnectReason.iceFailed(iceServers: [ICEServer(urls: ["turn:relay.example.test:3478"])])
            == .relayUnreachable)
}

@Test func reasonsSentToAnOlderGoServiceFallBackToNetworkInterrupted() {
    for reason in [DisconnectReason.relayNotConfigured, .relayUnreachable] {
        #expect(reason.reported(toServiceProtocol: 2) == reason)
        #expect(reason.reported(toServiceProtocol: 3) == reason)
        // A Go service before DKS-273 closes the connection with 1008 for a reason it does not know.
        #expect(reason.reported(toServiceProtocol: 1) == .networkInterrupted)
        #expect(reason.reported(toServiceProtocol: nil) == .networkInterrupted)
    }
    for reason in [DisconnectReason.hostOffline, .serverUnreachable, .reconnectTimedOut] {
        #expect(reason.reported(toServiceProtocol: 2) == .networkInterrupted, "\(reason) stays in the App")
    }
    for reason in [DisconnectReason.peerEnded, .networkInterrupted, .networkPathChanged, .sharedDisplayChanged] {
        #expect(reason.reported(toServiceProtocol: nil) == reason)
    }
}

@Test func reasonFromANewerPeerIsShownAsOther() throws {
    let json = #"{"type":"sessionEnded","sessionId":"s","reason":"relayBlockedByFirewall"}"#
    let message = try JSONDecoder().decode(SignalingMessage.self, from: Data(json.utf8))
    #expect(message.payload == .sessionEnded(sessionID: "s", reason: .other))
    #expect(SessionState.disconnected(.other).label == "已断开（其他原因）")
}

/// DKS-541: a session ended on purpose reads as a whole sentence that says who ended it. The admin console shows the
/// same words, so none of them speaks to「你」.
@Test func sessionsEndedOnPurposeReadAsSentences() {
    let labels: [DisconnectReason: String] = [
        .controllerDisconnected: "控制端断开了会话",
        .hostEndedSession: "Mac mini 上有人断开了会话",
        .hostDisconnected: "主机已下线，会话已结束",
        .peerEnded: "会话已结束",
    ]
    for (reason, label) in labels {
        #expect(SessionState.disconnected(reason).label == label)
    }
}

@Test func sessionStartCarriesTheGoServiceProtocolVersion() throws {
    let json = #"{"type":"sessionStarted","sessionId":"s","iceServers":[],"protocolVersion":2}"#
    let message = try JSONDecoder().decode(SignalingMessage.self, from: Data(json.utf8))
    #expect(message.protocolVersion == 2)
    let older = #"{"type":"sessionStarted","sessionId":"s","iceServers":[]}"#
    #expect(try JSONDecoder().decode(SignalingMessage.self, from: Data(older.utf8)).protocolVersion == nil)
}
