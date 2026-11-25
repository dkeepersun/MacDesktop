import CoreVideo
import HostCore
import RemoteCore
import Testing

@Test func hostRegistrationUsesHostRole() {
    let message = HostSignaling.registration(name: "Mac mini", installationID: "host-1")
    #expect(message.payload == .registerHost(name: "Mac mini", installationID: "host-1"))
}

@Test @MainActor func hostStartsSharingDisplayAndSendsOffer() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    var configuredServers: [ICEServer]?
    var configuredCodec: VideoCodec?
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, makePeer: { servers, codec in
        configuredServers = servers
        configuredCodec = codec
        return peer
    }, send: { sent.append($0) })

    let servers = [ICEServer(urls: ["stun:example.test"])]
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: servers)))

    #expect(configuredServers == servers)
    #expect(configuredCodec == .h264)
    #expect(capture.sink === peer.video)
    #expect(peer.steps == ["screen track", "input", "offer"])
    #expect(sent == [SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer"))])
}

@Test @MainActor func hostQueuesEarlyICEUntilAnswerAndIgnoresOtherSessions() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in peer }, send: { _ in })
    let candidate = ICECandidate(candidate: "valid-candidate", sdpMid: "0", sdpMLineIndex: 0)
    let other = ICECandidate(candidate: "other-candidate", sdpMid: "0", sdpMLineIndex: 0)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "old-session", candidate: other)))
    try await host.receive(SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: candidate)))
    try await host.receive(SignalingMessage(.answer(sessionID: "old-session", sdp: "old-answer")))
    #expect(peer.steps == ["screen track", "input", "offer"])

    try await host.receive(SignalingMessage(.answer(sessionID: "session-1", sdp: "remote-answer")))
    #expect(peer.steps == ["screen track", "input", "offer", "remote-answer", "valid-candidate"])

    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    #expect(capture.sink == nil)
    #expect(peer.steps.last == "close")
}

@MainActor private final class OfferPeer: SessionPeer {
    let video = VideoSink()
    var steps: [String] = []
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }

    func addScreenTrack() throws -> any ScreenVideoSink {
        steps.append("screen track")
        return video
    }

    func createDataChannel(label: String) throws {
        steps.append(label)
    }

    func makeOffer() async throws -> String {
        steps.append("offer")
        return "local-offer"
    }

    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        #expect(type == .answer)
        steps.append(sdp)
    }

    func makeAnswer() async throws -> String { throw UnexpectedCall.makeAnswer }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws { steps.append(candidate.candidate) }
    func close() { steps.append("close") }

    private enum UnexpectedCall: Error {
        case makeAnswer
    }
}

private final class VideoSink: ScreenVideoSink {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64) {}
}

@MainActor private final class Capture: DisplayCapture {
    var sink: (any ScreenVideoSink)?

    func start(sendingTo sink: any ScreenVideoSink) async throws {
        self.sink = sink
    }

    func stop() async {
        sink = nil
    }
}
