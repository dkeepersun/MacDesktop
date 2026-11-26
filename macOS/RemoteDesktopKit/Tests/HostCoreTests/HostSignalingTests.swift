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
    var onConnectionChange: ConnectionChangeHandler?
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

@Test @MainActor func hostShowsSessionPathIdentityAndEndReasons() async throws {
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: { sent.append($0) })
    let start = SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "Book"))
    try await engine.receive(start)
    #expect(engine.state == .connecting)
    #expect(engine.controllerName == "Book")
    await peer.onConnectionChange?(.direct)
    #expect(engine.state == .direct)
    await engine.disconnect()
    #expect(engine.state == .disconnected(.peerEnded))
    #expect(sent.last?.payload == .sessionEnded(sessionID: "s", reason: .peerEnded))
    try await engine.receive(start)
    await peer.onConnectionChange?(.failed)
    #expect(engine.state == .disconnected(.networkInterrupted))
    try await engine.receive(start)
    try await engine.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))
    #expect(engine.state == .disconnected(.controllerDisconnected))
}

@Test @MainActor func hostRetriesWithBackoffAndRegistersAgain() async {
    var attempts = 0
    var sent: [SignalingMessage] = []
    var delays: [Duration] = []
    let signaling = HostSignaling(makeConnection: {
        attempts += 1
        return ReconnectSocket(canRegister: attempts != 2) { sent.append($0) }
    }, sleep: { delay in
        delays.append(delay)
        if delays.count == 3 { throw CancellationError() }
    })
    let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    await signaling.run(engine: engine, name: "mini", installationID: "host")
    #expect(delays == [.seconds(1), .seconds(2), .seconds(1)])
    #expect(sent.map(\.payload) == Array(repeating: .registerHost(name: "mini", installationID: "host"), count: 2))
}

@MainActor private final class ReconnectSocket: SignalingConnection {
    var replaced = false
    let canRegister: Bool
    let record: (SignalingMessage) -> Void

    init(canRegister: Bool, record: @escaping (SignalingMessage) -> Void) {
        self.canRegister = canRegister
        self.record = record
    }

    func send(_ message: SignalingMessage) async throws {
        guard canRegister else { throw CancellationError() }
        record(message)
    }

    func run(registering register: @MainActor () async throws -> Void,
             receiving receive: @MainActor (SignalingMessage) async throws -> Void) async throws {
        try await register()
        if replaced { throw SignalingClose.registrationReplaced }
    }
}

@Test @MainActor func peerCreationFailureEndsAllocatedSession() async throws {
    var sent: [SignalingMessage] = []
    let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in throw CancellationError() },
                                   send: { sent.append($0) })
    try await engine.receive(SignalingMessage(.sessionStarted(sessionID: "failed", iceServers: [])))
    #expect(engine.state == .disconnected(.networkInterrupted))
    #expect(sent.last?.payload == .sessionEnded(sessionID: "failed", reason: .networkInterrupted))
}

@Test @MainActor func replacedHostLeavesNewRegistrationOnline() async {
    var attempts = 0
    let signaling = HostSignaling(makeConnection: {
        attempts += 1
        let socket = ReconnectSocket(canRegister: true) { _ in }
        socket.replaced = true
        return socket
    }, sleep: { _ in
        Issue.record("Replaced host scheduled a reconnect")
        throw CancellationError()
    })
    let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    await signaling.run(engine: engine, name: "mini", installationID: "host")
    #expect(attempts == 1)
}
