import CoreVideo
import HostCore
import RemoteCore
import Testing

@Test func hostRegistrationUsesHostRole() {
    let message = HostSignaling.registration(name: "Mac mini", installationID: "host-1")
    #expect(message.payload == .registerHost(name: "Mac mini", installationID: "host-1"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostStartsSharingDisplayAndSendsOffer() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    var configuredServers: [ICEServer]?
    var configuredCodec: VideoCodec?
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    let host = HostSessionEngine(capture: capture, makePeer: { servers, codec in
        configuredServers = servers
        configuredCodec = codec
        return peer
    }, send: { messages.continuation.yield($0) })

    let servers = [ICEServer(urls: ["stun:example.test"])]
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: servers)))

    var sent = messages.stream.makeAsyncIterator()
    #expect(await sent.next() == SignalingMessage(.offer(sessionID: "session-1", sdp: "local-offer")))
    #expect(configuredServers == servers)
    #expect(configuredCodec == .h264)
    #expect(capture.sink === peer.video)
    #expect(peer.channelLabels == ["input"])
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
    var applied = peer.appliedCandidates.stream.makeAsyncIterator()
    #expect(await applied.next() == candidate)
    #expect(peer.steps == ["remote-answer", "valid-candidate"])
    await host.close()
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
    let video = VideoSink()
    var channelLabels: [String] = []
    var steps: [String] = []
    var beforeAnswer: (() async -> Void)?
    let appliedCandidates = AsyncStream.makeStream(of: ICECandidate.self)
    var onPathChange: PeerPathHandler?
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
        await beforeAnswer?()
    }

    func makeAnswer() async throws -> String { throw UnexpectedCall.makeAnswer }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {
        steps.append(candidate.candidate)
        appliedCandidates.continuation.yield(candidate)
    }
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
    var beforeStop: (() async -> Void)?

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        self.sink = sink
    }

    func stop() async {
        await beforeStop?()
        sink = nil
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostShowsSelectedPathAndStopsCaptureBeforeEndNotificationCompletes() async throws {
    let capture = Capture()
    let peer = OfferPeer()
    let gate = AsyncStream.makeStream(of: Void.self)
    let offered = AsyncStream.makeStream(of: Void.self)
    let notifying = AsyncStream.makeStream(of: Void.self)
    defer { gate.continuation.finish() }
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in peer }) { message in
        if message.kind == .offer { offered.continuation.yield() }
        if case .sessionEnded(_, let reason) = message.payload {
            #expect(reason == .peerEnded)
            notifying.continuation.yield()
            for await _ in gate.stream { break }
        }
    }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    #expect(host.state == .connecting)
    var offers = offered.stream.makeAsyncIterator()
    _ = await offers.next()
    #expect(capture.sink != nil)
    #expect(host.controllerName == "工作电脑")
    await peer.onPathChange?(.direct)
    #expect(host.state == .direct)
    let end = Task { await host.disconnect() }
    var notifications = notifying.stream.makeAsyncIterator()
    _ = await notifications.next()
    #expect(capture.sink == nil)
    gate.continuation.finish()
    await end.value
    #expect(host.state == .disconnected(.peerEnded))
}

@Test @MainActor func hostRetriesWithBackoffAndRegistersOnRecovery() async throws {
    let socket = RetrySocket()
    let signaling = HostSignaling()
    var delays = [Duration]()
    let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in OfferPeer() }, send: signaling.send)
    await signaling.run(engine: engine, registration: HostSignaling.registration(name: "mini", installationID: "h"),
                        makeConnection: { socket }, sleep: { delay in
        delays.append(delay)
        if delays.count == 4 { throw CancellationError() }
    })
    #expect(delays == [.seconds(1), .seconds(2), .seconds(4), .seconds(1)])
    let registration = SignalingMessage(.registerHost(name: "mini", installationID: "h"))
    #expect(socket.sent == [registration, registration, registration])
    #expect(engine.state == .disconnected(.networkInterrupted))
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostNotifiesControllerWhileCaptureIsStopping() async throws {
    let capture = Capture()
    let release = AsyncStream.makeStream(of: Void.self)
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    defer { release.continuation.finish() }
    capture.beforeStop = {
        for await _ in release.stream { break }
    }
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in OfferPeer() }) {
        messages.continuation.yield($0)
    }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    var sent = messages.stream.makeAsyncIterator()
    #expect(await sent.next()?.kind == .offer)
    let deadline = Task {
        try await Task.sleep(for: .seconds(2))
        release.continuation.finish()
    }
    defer { deadline.cancel() }
    let end = Task { await host.disconnect() }
    #expect(await sent.next() == SignalingMessage(.sessionEnded(sessionID: "s", reason: .peerEnded)))
    #expect(capture.sink != nil)
    release.continuation.finish()
    await end.value
    #expect(capture.sink == nil)
}

@Test @MainActor func failedHostPeerCreationClearsIdentityAndNotifiesController() async throws {
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), makePeer: { _, _ in throw CancellationError() }) { sent.append($0) }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(host.controllerName == nil)
    #expect(sent == [SignalingMessage(.sessionEnded(sessionID: "s", reason: .networkInterrupted))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func remoteEndAllowsNextHostSessionWhileCaptureIsStopping() async throws {
    let first = Capture()
    var captures = [first, Capture()]
    let release = AsyncStream.makeStream(of: Void.self)
    let messages = AsyncStream.makeStream(of: SignalingMessage.self)
    defer { release.continuation.finish() }
    first.beforeStop = {
        for await _ in release.stream { break }
    }
    let host = HostSessionEngine(makeCapture: { captures.removeFirst() }, makePeer: { _, _ in OfferPeer() }) {
        messages.continuation.yield($0)
    }
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    var sent = messages.stream.makeAsyncIterator()
    try #require(await sent.next()?.kind == .offer)

    let deadline = Task {
        try await Task.sleep(for: .seconds(2))
        release.continuation.finish()
    }
    defer { deadline.cancel() }
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "first", reason: .controllerDisconnected)))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    #expect(await sent.next() == SignalingMessage(.offer(sessionID: "second", sdp: "local-offer")))
    #expect(first.sink != nil)
    release.continuation.finish()
    await host.close()
}

@MainActor private final class RetrySocket: SignalingConnection {
    var attempts = 0
    var sent = [SignalingMessage]()
    func send(_ message: SignalingMessage) async throws { sent.append(message) }
    func run(registering register: @MainActor () async throws -> Void,
             receiving receive: @MainActor (SignalingMessage) async throws -> Void) async throws {
        attempts += 1
        if attempts != 2 { try await register() }
        if attempts == 4 {
            try await receive(SignalingMessage(.sessionStarted(sessionID: "after-reconnect", iceServers: [])))
        }
        throw CancellationError()
    }
}

@Test @MainActor func hostEndsFailedPeerAndPreservesRemoteReason() async throws {
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: { sent.append($0) })
    for reason in [DisconnectReason.networkInterrupted, .controllerDisconnected] {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
        await peer.onPathChange?(.direct)
        if reason == .networkInterrupted {
            await peer.onPathChange?(.failed)
            #expect(sent.last == SignalingMessage(.sessionEnded(sessionID: "s", reason: reason)))
        } else {
            try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: reason)))
        }
        #expect(host.state == .disconnected(reason))
        #expect(peer.steps.last == "close")
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func endingSessionWhileCaptureStartsDiscardsLateOffer() async throws {
    let capture = SuspendedCapture()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in OfferPeer() }, send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    var starts = capture.starting.stream.makeAsyncIterator()
    _ = await starts.next()
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))
    #expect(host.state == .disconnected(.controllerDisconnected))
    capture.resume?.resume()
    var stops = capture.stoppedAfterStart.stream.makeAsyncIterator()
    _ = await stops.next()
    #expect(sent.isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostProcessesRemoteEndWhileApplyingAnswer() async throws {
    let peer = OfferPeer()
    let capture = Capture()
    let applying = AsyncStream.makeStream(of: Void.self)
    let release = AsyncStream.makeStream(of: Void.self)
    defer { release.continuation.finish() }
    var answerReturned = false
    peer.beforeAnswer = {
        applying.continuation.yield()
        for await _ in release.stream { break }
        answerReturned = !Task.isCancelled
    }
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let pump = Task {
        try await host.receive(SignalingMessage(.answer(sessionID: "s", sdp: "remote-answer")))
        var answers = applying.stream.makeAsyncIterator()
        _ = await answers.next()
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))
    }
    // A serial reader that awaits the fake must finish with the answer already returned.
    let deadline = Task {
        try await Task.sleep(for: .seconds(2))
        release.continuation.finish()
    }
    defer { deadline.cancel() }
    try await pump.value
    #expect(host.state == .disconnected(.controllerDisconnected))
    #expect(peer.steps.last == "close")
    #expect(!answerReturned)
}

@MainActor private final class SuspendedCapture: DisplayCapture {
    let starting = AsyncStream.makeStream(of: Void.self)
    let stoppedAfterStart = AsyncStream.makeStream(of: Void.self)
    var resume: CheckedContinuation<Void, Never>?
    var started = false

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        await withCheckedContinuation {
            resume = $0
            starting.continuation.yield()
        }
        started = true
    }

    func stop() async {
        if started { stoppedAfterStart.continuation.yield() }
    }
}
