import CoreVideo
import HostCore
import RemoteCore
import Testing
import Foundation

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
    #expect(peer.channelLabels == ["input"])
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
    #expect(peer.steps.isEmpty)

    try await host.receive(SignalingMessage(.answer(sessionID: "session-1", sdp: "remote-answer")))
    #expect(peer.steps == ["remote-answer", "valid-candidate"])
}

@Test @MainActor func hostStopsCaptureAndClosesPeerWhenSessionEnds() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    #expect(capture.sink == nil)
    #expect(peer.steps.last == "close")
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostSendsOfferBeforeBufferedLocalCandidate() async throws {
    let candidate = ICECandidate(candidate: "local", sdpMid: "0", sdpMLineIndex: 0)
    let peer = OfferPeer(localCandidates: AsyncStream { output in
        output.yield(candidate)
        output.finish()
    })
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    let host = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: { message in
        messages.continuation.yield(message)
    })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    var sent = messages.stream.makeAsyncIterator()
    #expect(await sent.next() == SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer")))
    #expect(await sent.next() == SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: candidate)))
    await host.close()
}

@MainActor private final class OfferPeer: SessionPeer {
    var onCursorShape: ((CursorShape) -> Void)?
    var canSend = true
    var sent: [CursorShape] = []
    func sendCursorShape(_ shape: CursorShape) -> Bool {
        if canSend { sent.append(shape) }
        return canSend
    }

    let video = VideoSink()
    var channelLabels: [String] = []
    var steps: [String] = []
    let localCandidates: AsyncStream<ICECandidate>

    init(localCandidates: AsyncStream<ICECandidate> = AsyncStream { $0.finish() }) {
        self.localCandidates = localCandidates
    }

    func addSharedDisplayTrack() throws -> any SharedDisplayVideoSink {
        return video
    }

    func createDataChannel(label: String) throws {
        channelLabels.append(label)
    }

    func makeOffer() async throws -> String {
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

private final class VideoSink: SharedDisplayVideoSink {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64) {}
}

@MainActor private final class Capture: DisplayCapture {
    var sink: (any SharedDisplayVideoSink)?

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        self.sink = sink
    }

    func stop() async {
        sink = nil
    }
}

@Test @MainActor func hostSendsEachImageOncePerSessionAfterSuccessfulDelivery() async throws {
    let peer = OfferPeer()
    let source = FakeCursorSource()
    let host = HostSessionEngine(capture: Capture(), cursorSource: source, makePeer: { _, _ in peer }, send: { _ in })
    let image = Data([1, 2])
    let first = CursorShape(image: image, hotSpotX: 0, hotSpotY: 1)
    let moved = CursorShape(image: image, hotSpotX: 1, hotSpotY: 0)
    let other = CursorShape(image: Data([3]), hotSpotX: 0, hotSpotY: 0)
    for id in ["first", "second"] {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: id, iceServers: [])))
        peer.canSend = false
        source.sample?(first)
        peer.canSend = true
        source.sample?(first)
        source.sample?(first)
        source.sample?(moved)
        source.sample?(other)
        source.sample?(first)
        #expect(peer.sent == [first, moved.reference, other, first.reference])
        peer.sent.removeAll()
        await host.close()
        #expect(source.sample == nil)
    }
}

@MainActor private final class FakeCursorSource: CursorSource {
    var sample: ((CursorShape) -> Void)?
    func start(_ sample: @escaping (CursorShape) -> Void) { self.sample = sample }
    func stop() { sample = nil }
}
