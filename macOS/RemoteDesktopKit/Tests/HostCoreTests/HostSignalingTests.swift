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
    var onInput: ((InputChannelEvent) -> Void)?
    var acceptsInput = true
    let canSendMouseMove = true
    var sentInput: [InputMessage] = []
    func sendInput(_ message: InputMessage) -> Bool {
        guard acceptsInput else { return false }
        sentInput.append(message)
        return true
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
    var displayBounds: CGRect? = CGRect(x: -400, y: 100, width: 200, height: 100)
    var sink: (any SharedDisplayVideoSink)?

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        self.sink = sink
    }

    func stop() async {
        sink = nil
    }
}

@Test @MainActor func hostDragsEchoesAndReleasesOnEveryExit() async throws {
    enum Ending: CaseIterable { case releaseAll, channelClosed, sessionEnded }
    for ending in Ending.allCases {
        let peer = OfferPeer()
        var posted: [PostedMouseEvent] = []
        let host = HostSessionEngine(capture: Capture(), inject: { posted.append($0); return true },
                                     makePeer: { _, _ in peer }, send: { _ in })
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
        let center = CGPoint(x: 0.5, y: 0.5)
        let point = CGPoint(x: -300, y: 150)
        peer.onInput?(.message(InputMessage(1, .down(.left, 2, center))))
        peer.onInput?(.message(InputMessage(2, .move(center))))
        switch ending {
        case .releaseAll: peer.onInput?(.message(InputMessage(3, .releaseAll)))
        case .channelClosed: peer.onInput?(.closed)
        case .sessionEnded: try await host.receive(SignalingMessage(.sessionEnded(sessionID: "s", reason: .controllerDisconnected)))
        }
        #expect(posted == [
            PostedMouseEvent(type: .leftMouseDown, point: point, button: .left, clickCount: 2),
            PostedMouseEvent(type: .leftMouseDragged, point: point, button: .left, clickCount: 2),
            PostedMouseEvent(type: .leftMouseUp, point: point, button: .left, clickCount: 2)
        ])
        let ids: [UInt64] = ending == .releaseAll ? [1, 2, 3] : [1, 2]
        #expect(peer.sentInput == ids.map { InputMessage($0, .echo) })
        await host.close()
    }
}

@Test(arguments: [false, true]) @MainActor func disconnectRetriesRejectedReleaseImmediately(channelClosed: Bool) async throws {
    let peer = OfferPeer()
    var types: [CGEventType] = []
    var failedFirstRelease = false
    let host = HostSessionEngine(capture: Capture(), inject: {
        if $0.type == .rightMouseUp && !failedFirstRelease {
            failedFirstRelease = true
            return false
        }
        types.append($0.type)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "first", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .down(.right, 1, .zero))))
    peer.onInput?(.message(InputMessage(2, .down(.left, 1, .zero))))
    if channelClosed { peer.onInput?(.closed) } else { await host.close() }
    #expect(types == [.rightMouseDown, .leftMouseDown, .leftMouseUp, .rightMouseUp])
    await host.close()
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .move(.zero))))
    #expect(types.last == .mouseMoved)
    await host.close()
}

@Test @MainActor func hostTracksBothButtonsAtSharedDisplayEdge() async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), inject: { posted.append($0); return true },
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    let edge = CGPoint(x: 1, y: 1)
    let actions: [InputMessage.Action] = [
        .down(.left, 1, edge), .down(.right, 1, edge), .move(edge), .up(.right, 1, edge), .move(edge), .releaseAll
    ]
    for (index, action) in actions.enumerated() {
        peer.onInput?(.message(InputMessage(UInt64(index + 1), action)))
    }
    #expect(posted.map(\.type) == [.leftMouseDown, .rightMouseDown, .rightMouseDragged, .rightMouseUp,
                                  .leftMouseDragged, .leftMouseUp])
    #expect(posted.allSatisfy { $0.point == CGPoint(x: -201, y: 199) })
    #expect(peer.sentInput == (1...6).map { InputMessage(UInt64($0), .echo) })
    await host.close()
}

@Test @MainActor func rejectedMouseUpRetriesAtEdgeWithoutReleasingOtherButton() async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    var reject = true
    let host = HostSessionEngine(capture: Capture(), inject: { event in
        if event.type == .rightMouseUp && reject {
            reject = false
            return false
        }
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .down(.left, 1, .zero))))
    peer.onInput?(.message(InputMessage(2, .down(.right, 1, .zero))))
    peer.onInput?(.message(InputMessage(3, .up(.right, 1, CGPoint(x: 1, y: 1)))))
    peer.onInput?(.message(InputMessage(4, .move(.zero))))
    #expect(posted.map(\.type) == [.leftMouseDown, .rightMouseDown, .rightMouseUp, .leftMouseDragged])
    #expect(posted.first(where: { $0.type == .rightMouseUp })?.point == CGPoint(x: -201, y: 199))
    #expect(peer.sentInput == (1...4).map { InputMessage(UInt64($0), .echo) })
    await host.close()
}

@Test @MainActor func hostRetriesUnsentEchoesInOrderWithoutReinjecting() async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), inject: { posted.append($0); return true },
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
    peer.acceptsInput = false
    peer.onInput?(.message(InputMessage(1, .move(.zero))))
    peer.onInput?(.message(InputMessage(2, .move(.zero))))
    peer.acceptsInput = true
    try await Task.sleep(for: .milliseconds(250))
    #expect(peer.sentInput == [InputMessage(1, .echo), InputMessage(2, .echo)])
    #expect(posted.count == 2)
    await host.close()
}
