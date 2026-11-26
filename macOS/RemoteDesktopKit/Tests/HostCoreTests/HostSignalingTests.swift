import Foundation
import Network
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

    try await eventually { !sent.isEmpty }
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
    try await eventually { peer.steps.count == 2 }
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
    var onConnectionChange: ((SessionState) -> Void)?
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

    var offer: () async throws -> String = { "local-offer" }
    func makeOffer() async throws -> String {
        try await offer()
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

@Test @MainActor func disconnectDuringOfferPreventsLateOffer() async throws {
    let peer = OfferPeer()
    let gate = AsyncStream.makeStream(of: Void.self)
    let entered = AsyncStream.makeStream(of: Void.self)
    peer.offer = {
        entered.continuation.yield()
        for await _ in gate.stream {}
        return "late"
    }
    var messages: [SignalingMessage] = []
    let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: { messages.append($0) })
    try await engine.receive(SignalingMessage(.sessionStarted(sessionID: "a", iceServers: [], controllerName: "Book")))
    #expect(engine.state == .connecting)
    #expect(engine.controllerName == "Book")
    var events = entered.stream.makeAsyncIterator()
    _ = await events.next()
    try await engine.receive(SignalingMessage(.sessionEnded(sessionID: "a", reason: .peerEnded)))
    gate.continuation.finish()
    #expect(engine.state == .disconnected(.peerEnded))
    #expect(peer.steps.last == "close")
    await Task.yield()
    #expect(messages.isEmpty)
}

@MainActor private func eventually(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition())
}

@Test @MainActor func hostShowsDirectUntilLocalRemoteOrWebRTCDisconnect() async throws {
    for reason: DisconnectReason in [.peerEnded, .controllerDisconnected, .networkInterrupted] {
        let peer = OfferPeer()
        var sent: [SignalingMessage] = []
        let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: { sent.append($0) })
        try await engine.receive(SignalingMessage(.sessionStarted(sessionID: "a", iceServers: [], controllerName: "Book")))
        #expect(engine.state == .connecting)
        peer.onConnectionChange?(.direct)
        #expect(engine.state == .direct)
        switch reason {
        case .peerEnded: await engine.disconnect()
        case .networkInterrupted: peer.onConnectionChange?(.disconnected(reason))
        default: try await engine.receive(SignalingMessage(.sessionEnded(sessionID: "a", reason: reason)))
        }
        try await eventually { engine.state == .disconnected(reason) }
        #expect(engine.controllerName == nil)
        let ended = SignalingMessage(.sessionEnded(sessionID: "a", reason: reason))
        #expect(sent.contains(ended) == (reason != .controllerDisconnected))
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func unresponsiveSignalingEndsDirectSessionAndHostRegistersAgain() async throws {
    // Complete the WebSocket handshake and registration, then deliberately withhold pong.
    let options = NWProtocolWebSocket.Options()
    options.autoReplyPing = false
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
    let listener = try NWListener(using: parameters)
    let queue = DispatchQueue(label: "test.silent-signaling")
    let clients = AsyncStream.makeStream(of: NWConnection.self)
    listener.newConnectionHandler = { clients.continuation.yield($0) }
    queue.asyncAfter(deadline: .now() + 8) { clients.continuation.finish() }
    listener.start(queue: queue)
    defer { listener.cancel(); clients.continuation.finish() }
    try await eventually { (listener.port?.rawValue ?? 0) != 0 }
    let port = try #require(listener.port).rawValue
    var delays: [Duration] = []
    var engines: [HostSessionEngine] = []
    let peer = OfferPeer()
    let worker = Task {
        await HostSignaling.run(name: "mini", installationID: "host-1", makeConnection: {
            SignalingSocket(serverAddress: "127.0.0.1:\(port)", heartbeatInterval: .milliseconds(200),
                            pongTimeout: .milliseconds(200))
        }, connected: { connection in
            let engine = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: connection.send)
            engines.append(engine)
            return engine
        }, sleep: { delay in
            delays.append(delay)
            if delays.count > 2 { throw CancellationError() }
        })
    }
    defer { worker.cancel() }
    var sockets = clients.stream.makeAsyncIterator()
    var accepted: [NWConnection] = []
    defer { for client in accepted { client.cancel() } }
    for attempt in 0..<3 {
        let client = try #require(await sockets.next())
        queue.asyncAfter(deadline: .now() + 8) { client.cancel() }
        accepted.append(client)
        client.start(queue: queue)
        let bytes: Data = try await withCheckedThrowingContinuation { reply in
            client.receiveMessage { data, _, _, error in
                if let data { reply.resume(returning: data) }
                else { reply.resume(throwing: error ?? .posix(.ECONNRESET)) }
            }
        }
        #expect(try JSONDecoder().decode(SignalingMessage.self, from: bytes).payload == .registerHost(name: "mini", installationID: "host-1"))
        if attempt == 0 {
            let start = SignalingMessage(.sessionStarted(sessionID: "a", iceServers: []))
            let context = NWConnection.ContentContext(identifier: "start", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            client.send(content: try JSONEncoder().encode(start), contentContext: context, isComplete: true,
                        completion: .contentProcessed { _ in })
            try await eventually { engines.first?.state == .connecting }
            peer.onConnectionChange?(.direct)
            #expect(engines.first?.state == .direct)
        } else if attempt == 2 {
            let close = NWProtocolWebSocket.Metadata(opcode: .close)
            close.closeCode = .privateCode(4001)
            let context = NWConnection.ContentContext(identifier: "replaced", metadata: [close])
            client.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        }
    }
    #expect(engines.first?.state == .disconnected(.networkInterrupted))
    await worker.value
    #expect(delays == [.seconds(1), .seconds(2)])
}
