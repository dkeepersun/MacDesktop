import Foundation
@testable import RemoteCore
import Testing
import WebRTC

/// DKS-595: the controller's `ForceTURNRelay` limits ICE to the TURN relay; off, ICE tries every path as before. The
/// factory asks for each peer, so a change takes effect with the next session.
@Test @MainActor func relayOnlyLimitsICEOfTheNextPeerToTheRelay() throws {
    let setting = RelaySetting()
    let factory = WebRTCSessionFactory(relayOnly: { setting.relayOnly })
    let turn = [ICEServer(urls: ["turn:relay.example.test:3478"], username: "u", credential: "c")]

    let everyPath = try factory.makePeer(iceServers: turn, codec: .h264)
    defer { everyPath.close() }
    #expect(WebRTCSessionFactory.iceTransportPolicy(of: everyPath) == .all)

    setting.relayOnly = true
    let relayed = try factory.makePeer(iceServers: turn, codec: .h264)
    defer { relayed.close() }
    #expect(WebRTCSessionFactory.iceTransportPolicy(of: relayed) == .relay)
    // A peer made before keeps its policy.
    #expect(WebRTCSessionFactory.iceTransportPolicy(of: everyPath) == .all)
}

@MainActor private final class RelaySetting {
    var relayOnly = false
}

@Test @MainActor func peersUseEveryPathByDefault() throws {
    let peer = try WebRTCSessionFactory().makePeer(iceServers: [], codec: .h264)
    defer { peer.close() }
    #expect(WebRTCSessionFactory.iceTransportPolicy(of: peer) == .all)
}
