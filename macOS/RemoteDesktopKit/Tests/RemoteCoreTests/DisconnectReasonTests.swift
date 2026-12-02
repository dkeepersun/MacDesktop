import Foundation
import RemoteCore
import Testing

@Test func detailedReasonsTellTheUserWhatToCheck() {
    let labels: [DisconnectReason: String] = [
        .hostOffline: "已断开（Mac mini 已离线，可能已休眠或断网）",
        .serverUnreachable: "已断开（连不上 Go 服务，请检查本机网络）",
        .relayNotConfigured: "已断开（无法建立连接：直连不通，Go 服务没有配置 TURN 中继）",
        .relayUnreachable: "已断开（无法建立连接：直连不通，也连不上 TURN 中继）",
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

@Test func reasonsOnlyTheControllerDerivesStayInTheApp() {
    for reason in [DisconnectReason.hostOffline, .serverUnreachable, .reconnectTimedOut] {
        #expect(reason.reportedToGoService == .networkInterrupted, "\(reason) stays in the App")
    }
    for reason in [DisconnectReason.peerEnded, .networkInterrupted, .networkPathChanged, .sharedDisplayChanged,
                   .relayNotConfigured, .relayUnreachable, .hostUpdating] {
        #expect(reason.reportedToGoService == reason)
    }
}

/// DKS-595: the host's end for an update has its own wire value, in both directions, and is not a network failure
/// the controller would reconnect after.
@Test func hostUpdatingRoundTripsOnTheWire() throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "signaling/session-ended-host-updating.json"))
    let message = try JSONDecoder().decode(SignalingMessage.self, from: data)
    #expect(message.payload == .sessionEnded(sessionID: "session-1", reason: .hostUpdating))
    let encoded = try JSONEncoder().encode(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostUpdating)))
    let json = try JSONSerialization.jsonObject(with: encoded) as? [String: String]
    #expect(json == ["type": "sessionEnded", "sessionId": "session-1", "reason": "hostUpdating"])
    #expect(!DisconnectReason.hostUpdating.isInterruption)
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
        .hostUpdating: "Mac mini 正在安装更新，会话已结束",
        .hostDisconnected: "主机已下线，会话已结束",
        .peerEnded: "会话已结束",
    ]
    for (reason, label) in labels {
        #expect(SessionState.disconnected(reason).label == label)
    }
}
