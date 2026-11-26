import AppKit
import CoreVideo
import Foundation
@testable import HostCore
import Network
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

@Test(.timeLimit(.minutes(1))) @MainActor func hostPostsSharedDisplayMouseEventsAndEchoesTheirIDs() async throws {
    let peer = OfferPeer()
    var posted: [PostedMouseEvent] = []
    let host = HostSessionEngine(capture: Capture(), inject: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    try #require(peer.onInput != nil)

    let center = CGPoint(x: 0.5, y: 0.5)
    let actions: [InputMessage.Action] = [
        .move(.zero), .down(.left, 2, center), .move(CGPoint(x: 1, y: 1)),
        .up(.left, 2, center), .down(.right, 1, center), .down(.left, 1, center), .releaseAll,
    ]
    var echoes = peer.echoes.stream.makeAsyncIterator()
    for (index, action) in actions.enumerated() {
        let id = UInt64(index + 1)
        peer.onInput?(.message(InputMessage(id, action)))
        #expect(await echoes.next() == InputMessage(id, .echo))
    }

    let centerOnDisplay = CGPoint(x: 0, y: 275)
    #expect(posted == [
        PostedMouseEvent(kind: .move, point: CGPoint(x: -400, y: 50)),
        PostedMouseEvent(kind: .down(.left), point: centerOnDisplay, clickCount: 2),
        PostedMouseEvent(kind: .drag(.left), point: CGPoint(x: 399, y: 499), clickCount: 2),
        PostedMouseEvent(kind: .up(.left), point: centerOnDisplay, clickCount: 2),
        PostedMouseEvent(kind: .down(.right), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .down(.left), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .up(.left), point: centerOnDisplay, clickCount: 1),
        PostedMouseEvent(kind: .up(.right), point: centerOnDisplay, clickCount: 1),
    ])
    await host.close()
}

private enum ReleaseTrigger: CaseIterable {
    case releaseAll
    case channelClose
    case sessionEnd
}

@Test(.timeLimit(.minutes(1)), arguments: ReleaseTrigger.allCases)
@MainActor private func hostRetriesRejectedReleaseWithoutMoreInput(trigger: ReleaseTrigger) async throws {
    let peer = OfferPeer()
    let recovered = AsyncStream.makeStream(of: Void.self)
    var attempted: [PostedMouseEvent.Kind] = []
    var rejectRightUp = true
    let host = HostSessionEngine(capture: Capture(), inject: { event in
        attempted.append(event.kind)
        if event.kind == .up(.right) {
            if rejectRightUp {
                rejectRightUp = false
                return false
            }
            recovered.continuation.yield()
        }
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    var echoes = peer.echoes.stream.makeAsyncIterator()
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    deliver(.message(InputMessage(2, .down(.right, 2, .zero))))
    #expect(await echoes.next() == InputMessage(1, .echo))
    #expect(await echoes.next() == InputMessage(2, .echo))

    switch trigger {
    case .releaseAll:
        deliver(.message(InputMessage(3, .releaseAll)))
    case .channelClose:
        deliver(.closed)
        deliver(.message(InputMessage(3, .move(.zero))))
    case .sessionEnd:
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    }

    let recoveredInTime = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            var posted = recovered.stream.makeAsyncIterator()
            return await posted.next() != nil
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(2))
            return false
        }
        defer { group.cancelAll() }
        return await group.next() ?? false
    }
    #expect(recoveredInTime)
    if trigger == .releaseAll, recoveredInTime {
        #expect(await echoes.next() == InputMessage(3, .echo))
    }
    #expect(attempted == [.down(.left), .down(.right), .up(.right), .up(.left), .up(.right)])
    await host.close()

    if trigger == .channelClose {
        try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
        deliver(.message(InputMessage(4, .down(.right, 1, .zero))))
        peer.onInput?(.message(InputMessage(1, .move(.zero))))
        #expect(await echoes.next() == InputMessage(1, .echo))
        #expect(attempted.last == .move)
        await host.close()
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostRetriesRejectedEchoWithoutReorderingLaterEchoes() async throws {
    let peer = OfferPeer()
    peer.rejectEchoOnce = 2
    let host = HostSessionEngine(capture: Capture(), inject: { _ in true }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    deliver(.message(InputMessage(2, .move(CGPoint(x: 0.5, y: 0.5)))))
    deliver(.message(InputMessage(3, .up(.left, 1, .zero))))

    #expect(await echoIDs(through: 3, from: peer.echoes.stream) == [1, 2, 3])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostCoalescesQueuedMovementAcrossReleaseRetry() async throws {
    let peer = OfferPeer()
    let firstReleaseAttempt = AsyncStream.makeStream(of: Void.self)
    var rejectLeftUp = true
    let host = HostSessionEngine(capture: Capture(), inject: { event in
        if event.kind == .up(.left), rejectLeftUp {
            rejectLeftUp = false
            firstReleaseAttempt.continuation.yield()
            return false
        }
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    deliver(.message(InputMessage(2, .up(.left, 1, .zero))))
    var attempts = firstReleaseAttempt.stream.makeAsyncIterator()
    _ = await attempts.next()

    deliver(.message(InputMessage(3, .move(CGPoint(x: 0.1, y: 0.1)))))
    deliver(.message(InputMessage(4, .move(CGPoint(x: 0.2, y: 0.2)))))
    deliver(.message(InputMessage(4, .down(.left, 1, .zero))))
    deliver(.message(InputMessage(5, .down(.right, 1, .zero))))
    deliver(.message(InputMessage(6, .move(CGPoint(x: 0.3, y: 0.3)))))
    deliver(.message(InputMessage(7, .move(CGPoint(x: 0.4, y: 0.4)))))

    #expect(await echoIDs(through: 7, from: peer.echoes.stream) == [2, 4, 5, 7])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func repeatedHostCloseWaitsForSessionCleanup() async throws {
    let peer = OfferPeer()
    let stopping = AsyncStream.makeStream(of: Void.self)
    let continueStop = AsyncStream.makeStream(of: Void.self)
    let capture = Capture(beforeStopping: {
        stopping.continuation.yield()
        var resume = continueStop.stream.makeAsyncIterator()
        _ = await resume.next()
    })
    let host = HostSessionEngine(capture: capture, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let first = Task { await host.close() }
    var stops = stopping.stream.makeAsyncIterator()
    _ = await stops.next()

    let requested = AsyncStream.makeStream(of: Void.self)
    let second = Task {
        requested.continuation.yield()
        await host.close()
        return peer.steps.last == "close"
    }
    var requests = requested.stream.makeAsyncIterator()
    _ = await requests.next()
    continueStop.continuation.finish()

    #expect(await second.value)
    await first.value
}

private func echoIDs(through end: UInt64, from stream: AsyncStream<InputMessage>) async -> [UInt64] {
    await withTaskGroup(of: [UInt64].self) { group in
        group.addTask {
            var received: [UInt64] = []
            for await message in stream {
                received.append(message.eventID)
                if message.eventID == end { break }
            }
            return received
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(2))
            return []
        }
        defer { group.cancelAll() }
        return await group.next() ?? []
    }
}

@MainActor private final class OfferPeer: HostSessionPeer {
    var acceptsCursor = true
    var shapes: [CursorShape] = []
    func sendCursor(_ shape: CursorShape) -> Bool {
        guard acceptsCursor else { return false }
        shapes.append(shape)
        return true
    }

    let video = VideoSink()
    var channelLabels: [String] = []
    var steps: [String] = []
    var beforeAnswer: (() async -> Void)?
    let appliedCandidates = AsyncStream.makeStream(of: ICECandidate.self)
    var onPathChange: PeerPathHandler?
    let localCandidates: AsyncStream<ICECandidate>
    var onInput: ((InputChannelEvent) -> Void)?
    let canSendMouseMove = true
    let echoes = AsyncStream.makeStream(of: InputMessage.self)
    var rejectEchoOnce: UInt64?

    func sendInput(_ message: InputMessage) -> Bool {
        if message.eventID == rejectEchoOnce {
            rejectEchoOnce = nil
            return false
        }
        echoes.continuation.yield(message)
        return true
    }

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
    let displayBounds: CGRect? = CGRect(x: -400, y: 50, width: 800, height: 450)

    init(beforeStopping: @escaping @MainActor () async -> Void = {}) {
        beforeStop = beforeStopping
    }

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
    func close(with code: NWProtocolWebSocket.CloseCode.Defined) async {}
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

private enum StalledShutdownStep: CaseIterable {
    case none, sending, closing
}

@Test(.timeLimit(.minutes(1)), arguments: StalledShutdownStep.allCases)
@MainActor private func hostShutdownEndsSessionBeforeClosingSignaling(stall: StalledShutdownStep) async throws {
    let socket = ShutdownSocket(stall: stall)
    let signaling = HostSignaling()
    let capture = Capture()
    let peer = OfferPeer()
    var posted: [PostedMouseEvent.Kind] = []
    let host = HostSessionEngine(capture: capture, inject: {
        posted.append($0.kind)
        return true
    }, makePeer: { _, _ in peer }, send: signaling.send)
    let run = Task {
        await signaling.run(engine: host, registration: HostSignaling.registration(name: "mini", installationID: "h"),
                            makeConnection: { socket }, sleep: { _ in
            Issue.record("Host must not reconnect after shutdown")
            throw CancellationError()
        })
    }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(4))
        socket.finish()
    }
    defer {
        watchdog.cancel()
        socket.finish()
        run.cancel()
    }
    var offers = socket.offers.stream.makeAsyncIterator()
    let offer: Void? = await offers.next()
    try #require(offer != nil)
    let deliver = try #require(peer.onInput)
    var echoes = peer.echoes.stream.makeAsyncIterator()
    deliver(.message(InputMessage(1, .down(.left, 1, .zero))))
    #expect(await echoes.next() == InputMessage(1, .echo))

    await signaling.shutdown(engine: host)
    await signaling.shutdown(engine: host)
    #expect(host.state == .disconnected(.hostDisconnected))
    #expect(capture.sink == nil)
    #expect(posted == [.down(.left), .up(.left)])
    #expect(socket.events == [
        .end(SignalingMessage(.sessionEnded(sessionID: "s", reason: .hostDisconnected))),
        .close(.goingAway),
    ])
    // The held operation ignores cancellation and remains held until the test releases it.
    if stall != .none { #expect(socket.isStalled) }
    socket.finish()
    await run.value
}

@MainActor private final class ShutdownSocket: SignalingConnection {
    enum Event: Equatable {
        case end(SignalingMessage)
        case close(NWProtocolWebSocket.CloseCode.Defined)
    }

    let offers = AsyncStream.makeStream(of: Void.self)
    private let closed = AsyncStream.makeStream(of: Void.self)
    private let stall: StalledShutdownStep
    private var resume: CheckedContinuation<Void, Never>?
    private(set) var events: [Event] = []
    var isStalled: Bool { resume != nil }

    init(stall: StalledShutdownStep) { self.stall = stall }

    func send(_ message: SignalingMessage) async throws {
        if message.kind == .offer { offers.continuation.yield() }
        if message.kind == .sessionEnded {
            events.append(.end(message))
            if stall == .sending { await withCheckedContinuation { resume = $0 } }
        }
    }

    func close(with code: NWProtocolWebSocket.CloseCode.Defined) async {
        events.append(.close(code))
        if stall == .closing { await withCheckedContinuation { resume = $0 } }
        closed.continuation.finish()
    }

    func run(registering register: @MainActor () async throws -> Void,
             receiving receive: @MainActor (SignalingMessage) async throws -> Void) async throws {
        try await register()
        try await receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [])))
        for await _ in closed.stream {}
    }

    func finish() {
        resume?.resume()
        resume = nil
        offers.continuation.finish()
        closed.continuation.finish()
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

@Test @MainActor func duplicateWebRTCFailuresEndHostSessionOnce() async throws {
    let peer = OfferPeer()
    var sent: [SignalingMessage] = []
    let host = HostSessionEngine(capture: Capture(), makePeer: { _, _ in peer }, send: { sent.append($0) })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "s", iceServers: [], controllerName: "工作电脑")))
    let reportPath = try #require(peer.onPathChange)
    await reportPath(.direct)
    #expect(host.state == .direct)

    // Both the overall connection and ICE can report failure for the same peer.
    let overallFailure = Task { await reportPath(.failed) }
    await reportPath(.failed)
    await overallFailure.value
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(host.controllerName == nil)
    #expect(peer.steps.filter { $0 == "close" }.count == 1)
    #expect(sent.filter { $0.kind == .sessionEnded } == [
        SignalingMessage(.sessionEnded(sessionID: "s", reason: .networkInterrupted)),
    ])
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
    let displayBounds: CGRect? = nil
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

@MainActor private final class FakeCursorSource: CursorSource {
    var sample: ((CursorShape) async -> Void)?
    func start(_ sample: @escaping (CursorShape) async -> Void) { self.sample = sample }
    func stop() { sample = nil }
}

@Test @MainActor func hostSendsEachImageOncePerSession() async throws {
    let peer = OfferPeer()
    let source = FakeCursorSource()
    let host = HostSessionEngine(capture: Capture(), cursorSource: source, makePeer: { _, _ in peer }, send: { _ in })
    let bitmap = Data([1, 2, 3])
    let arrow = CursorShape(hash: "arrow", hotSpotX: 4, hotSpotY: 9, image: bitmap)
    let text = CursorShape(hash: "text", hotSpotX: 3, hotSpotY: 1, image: Data([8]))
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "one", iceServers: [])))
    peer.acceptsCursor = false
    await source.sample?(arrow)
    peer.acceptsCursor = true
    for shape in [arrow, arrow, text, arrow] { await source.sample?(shape) }
    await source.sample?(CursorShape(hash: "arrow", hotSpotX: 5, hotSpotY: 2, image: bitmap))
    try await host.receive(SignalingMessage(.sessionEnded(sessionID: "one", reason: .controllerDisconnected)))
    #expect(source.sample == nil)
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "two", iceServers: [])))
    await source.sample?(arrow)
    #expect(peer.shapes.map(\.hash) == ["arrow", "text", "arrow", "arrow", "arrow"])
    #expect(peer.shapes.map(\.hotSpotX) == [4, 3, 4, 5, 4])
    #expect(peer.shapes.map(\.hotSpotY) == [9, 1, 9, 2, 9])
    #expect(peer.shapes.map(\.image) == [bitmap, Data([8]), nil, nil, bitmap])
    await host.close()
}

@Test @MainActor func retinaCursorRetainsPointSizeAndPixelDetail() throws {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 256, bitsPerPixel: 32
    ))
    let image = NSImage(size: NSSize(width: 32, height: 32))
    image.addRepresentation(bitmap)
    let cursor = NSCursor(image: image, hotSpot: NSPoint(x: 24, y: 24))
    let shape = try #require(SystemCursorSource().shape(for: cursor))
    let bytes = try #require(shape.image)
    let decoded = try #require(NSImage(data: bytes))
    #expect(decoded.size == NSSize(width: 32, height: 32))
    #expect(decoded.representations.first?.pixelsWide == 64)
    #expect(shape.hotSpotX == 24 && shape.hotSpotY == 24)
}
