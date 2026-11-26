import ControllerCore
import Foundation
import Network
import RemoteCore
import Testing

@Test(.timeLimit(.minutes(1))) @MainActor func replacingSignalingWaitsForOldConnectionAndClosesItsSession() async throws {
    let first = FakeSignalingConnection()
    let peer = AnswerPeer()
    let superseded = FakeSignalingConnection {
        Issue.record("Superseded connection started")
    }
    let second = FakeSignalingConnection {
        #expect(first.ended)
        #expect(peer.closed)
    }
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1", makePeer: { _, _ in peer },
        makeConnection: { address in
            if address == "first" { return first }
            return address == "second" ? second : superseded
        }
    )
    defer {
        first.finish()
        superseded.finish()
        second.finish()
    }

    controller.connect(to: "first")
    try await first.waitForRegistration()
    try await first.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await first.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))

    controller.name = "改名后的控制端"
    controller.connect(to: "superseded")
    controller.connect(to: "second")
    #expect(controller.hosts.isEmpty)
    try await second.waitForRegistration()
    #expect(first.ended)
    #expect(controller.state == .disconnected(.controllerDisconnected))
    #expect(peer.closed)
    #expect(second.sent == [SignalingMessage(.registerController(name: "改名后的控制端", installationID: "install-1"))])
}

@MainActor private final class FakeSignalingConnection: SignalingConnection {
    private struct Delivery {
        let message: SignalingMessage
        let completion: CheckedContinuation<Void, any Error>
    }

    private let incoming = AsyncStream.makeStream(of: Delivery.self)
    private let registered = AsyncStream.makeStream(of: Void.self)
    private(set) var sent: [SignalingMessage] = []
    private(set) var ended = false
    let answers = AsyncStream.makeStream(of: SignalingMessage.self)

    private let onRun: @MainActor () -> Void

    init(onRun: @escaping @MainActor () -> Void = {}) {
        self.onRun = onRun
    }

    func send(_ message: SignalingMessage) async throws {
        try Task.checkCancellation()
        sent.append(message)
        if message.kind == .answer { answers.continuation.yield(message) }
    }

    func close(with code: NWProtocolWebSocket.CloseCode.Defined) async { finish() }

    func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        onRun()
        defer {
            ended = true
            registered.continuation.finish()
        }
        try await register()
        registered.continuation.yield()
        for await delivery in incoming.stream {
            do {
                try await receive(delivery.message)
                delivery.completion.resume()
            } catch {
                delivery.completion.resume(throwing: error)
                throw error
            }
        }
    }

    func waitForRegistration() async throws {
        var registrations = registered.stream.makeAsyncIterator()
        let registration: Void? = await registrations.next()
        try #require(registration != nil)
    }

    func deliver(_ message: SignalingMessage) async throws {
        try await withCheckedThrowingContinuation { completion in
            let result = incoming.continuation.yield(Delivery(message: message, completion: completion))
            if case .terminated = result {
                completion.resume(throwing: CancellationError())
            }
        }
    }

    func finish() {
        incoming.continuation.finish()
    }
}

@MainActor private struct ControllerFixture {
    let connection = FakeSignalingConnection()
    let peer = AnswerPeer()
    let controller: ControllerSessionEngine
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)

    init() async throws {
        controller = ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { [peer] _, _ in peer },
            makeConnection: { [connection] _ in connection }
        )
        controller.connect(to: "server")
        try await connection.waitForRegistration()
    }

    func startSession() async throws {
        try #require(await controller.requestSession(with: host))
        try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerRegistersWithInstallationIDAndName() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    #expect(fixture.connection.sent == [SignalingMessage(.registerController(name: "MacBook", installationID: "install-1"))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerListsOnlyOnlineHosts() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.connection.deliver(SignalingMessage(.deviceList([
        fixture.host,
        Device(role: .host, name: "Offline", installationID: "mini-2", online: false),
        Device(role: .controller, name: "MacBook", installationID: "install-1", online: true),
    ])))
    #expect(fixture.controller.hosts == [fixture.host])
}

@Test(.timeLimit(.minutes(1))) @MainActor func selectingHostRequestsItsSessionOnce() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    #expect(try await fixture.controller.requestSession(with: fixture.host))
    let other = Device(role: .host, name: "Other", installationID: "mini-3", online: true)
    #expect(try await !fixture.controller.requestSession(with: other))
    #expect(try await fixture.controller.requestSession(with: fixture.host))
    #expect(Array(fixture.connection.sent.dropFirst()) == [SignalingMessage(.sessionRequest(hostInstallationID: "mini-1"))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func repeatedOfferReceivesOneAnswer() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let offer = SignalingMessage(.offer(sessionID: "session-1", sdp: "remote-offer"))
    try await fixture.connection.deliver(offer)
    try await fixture.connection.deliver(offer)

    var replies = fixture.connection.answers.stream.makeAsyncIterator()
    try #require(await replies.next() != nil)
    #expect(fixture.peer.steps == ["remote-offer", "answer"])
    let answers = fixture.connection.sent.filter {
        if case .answer = $0.payload { return true }
        return false
    }
    #expect(answers == [SignalingMessage(.answer(sessionID: "session-1", sdp: "local-answer"))])
}

@Test(.timeLimit(.minutes(1))) @MainActor func signalingEndClearsHostsAndClosesSession() async throws {
    let fixture = try await ControllerFixture()
    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host])))
    try await fixture.startSession()
    fixture.connection.finish()
    var closure = fixture.peer.closure.stream.makeAsyncIterator()
    _ = await closure.next()
    #expect(fixture.controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.controller.hosts.isEmpty)
    #expect(try await !fixture.controller.requestSession(with: fixture.host))
}

@Test(.timeLimit(.minutes(1))) @MainActor func mouseFramePreservesButtonOrderAndCoalescesEachMoveSegment() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 50, width: 200, height: 100)
    let controller = fixture.controller

    controller.mouse(.down(.right, 1), at: CGPoint(x: 100, y: 10), in: picture)
    controller.mouse(.move, at: CGPoint(x: 20, y: 80), in: picture)
    controller.mouse(.move, at: CGPoint(x: 50, y: 75), in: picture)
    controller.mouse(.down(.left, 2), at: CGPoint(x: 60, y: 90), in: picture)
    controller.mouse(.move, at: CGPoint(x: 70, y: 100), in: picture)
    controller.mouse(.move, at: CGPoint(x: 150, y: 125), in: picture)
    controller.mouse(.move, at: CGPoint(x: 150, y: 180), in: picture)
    controller.displayFrame()
    controller.mouse(.up(.left, 2), at: CGPoint(x: 150, y: 125), in: picture)
    controller.displayFrame()

    #expect(fixture.peer.inputSent == [
        InputMessage(1, .move(CGPoint(x: 0.25, y: 0.25))),
        InputMessage(2, .down(.left, 2, CGPoint(x: 0.3, y: 0.4))),
        InputMessage(3, .move(CGPoint(x: 0.75, y: 0.75))),
        InputMessage(4, .up(.left, 2, CGPoint(x: 0.75, y: 0.75))),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func retriesOnlyTheRejectedBlackBarReleaseWithoutAFrame() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 40, y: 0, width: 120, height: 120)
    let position = CGPoint(x: 100, y: 60)
    let rightUp: InputMessage.Action = .up(.right, 1, CGPoint(x: 1, y: 0.5))
    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    fixture.controller.mouse(.down(.right, 1), at: position, in: picture)
    fixture.peer.rejectOnce = rightUp
    fixture.controller.mouse(.up(.right, 1), at: CGPoint(x: 181, y: 60), in: picture)

    #expect(await fixture.peer.waitForInput(rightUp) == InputMessage(3, rightUp))

    fixture.controller.mouse(.up(.left, 1), at: CGPoint(x: 181, y: 60), in: picture)
    #expect(fixture.peer.inputSent.map(\.action) == [
        .down(.left, 1, CGPoint(x: 0.5, y: 0.5)),
        .down(.right, 1, CGPoint(x: 0.5, y: 0.5)),
        rightUp,
        .up(.left, 1, CGPoint(x: 1, y: 0.5)),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossRetriesReleaseAllAndChannelCloseDiscardsPendingInput() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    let position = CGPoint(x: 50, y: 50)
    fixture.controller.mouse(.down(.left, 1), at: position, in: picture)
    fixture.peer.rejectOnce = .releaseAll
    fixture.controller.releaseInput()
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(2, .releaseAll))

    fixture.controller.mouse(.up(.left, 1), at: position, in: picture)
    fixture.controller.mouse(.move, at: position, in: picture)
    fixture.peer.onInput?(.closed)
    fixture.controller.displayFrame()
    fixture.controller.mouse(.down(.right, 1), at: position, in: picture)
    fixture.controller.releaseInput()
    #expect(fixture.peer.inputSent.map(\.action) == [.down(.left, 1, CGPoint(x: 0.5, y: 0.5)), .releaseAll])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func blackBarReleasePreservesTheLatestInPictureMove(rejectMove: Bool) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 40, y: 0, width: 120, height: 120)
    let down = InputMessage(1, .down(.left, 1, CGPoint(x: 0.5, y: 0.5)))
    let lastMove: InputMessage.Action = .move(CGPoint(x: 0.75, y: 0.25))

    fixture.controller.mouse(.down(.left, 1), at: CGPoint(x: 100, y: 60), in: picture)
    fixture.peer.canSendMouseMove = false
    fixture.controller.mouse(.move, at: CGPoint(x: 110, y: 40), in: picture)
    fixture.controller.displayFrame()
    fixture.controller.mouse(.move, at: CGPoint(x: 130, y: 30), in: picture)
    fixture.controller.mouse(.move, at: CGPoint(x: 185, y: 20), in: picture)
    if rejectMove {
        fixture.peer.canSendMouseMove = true
        fixture.peer.rejectOnce = lastMove
    }
    fixture.controller.mouse(.up(.left, 1), at: CGPoint(x: 185, y: 30), in: picture)
    if rejectMove {
        #expect(fixture.peer.inputSent == [down])
        fixture.controller.displayFrame()
    }
    #expect(fixture.peer.inputSent == [
        down, InputMessage(2, lastMove),
        InputMessage(3, .up(.left, 1, CGPoint(x: 1, y: 0.25))),
    ])
}

@MainActor private final class AnswerPeer: SessionPeer {
    var steps: [String] = []
    let closure = AsyncStream.makeStream(of: Void.self)
    private(set) var closed = false
    var beforeAnswer: (() async throws -> Void)?
    var onPathChange: PeerPathHandler?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var canSendMouseMove = true
    var rejectOnce: InputMessage.Action?
    private let inputMessages = AsyncStream.makeStream(of: InputMessage.self)
    private(set) var inputSent: [InputMessage] = []

    func sendInput(_ message: InputMessage) -> Bool {
        if rejectOnce == message.action {
            rejectOnce = nil
            return false
        }
        inputSent.append(message)
        inputMessages.continuation.yield(message)
        return true
    }

    func waitForInput(_ action: InputMessage.Action) async -> InputMessage? {
        let sent = inputMessages.stream
        return await withTaskGroup(of: InputMessage?.self) { group in
            group.addTask {
                for await message in sent where message.action == action { return message }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    func addSharedDisplayTrack() throws -> any SharedDisplayVideoSink { throw UnexpectedCall.addSharedDisplayTrack }
    func createDataChannel(label: String) throws { throw UnexpectedCall.createDataChannel }
    func makeOffer() async throws -> String { throw UnexpectedCall.makeOffer }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        #expect(type == .offer)
        steps.append(sdp)
    }

    func makeAnswer() async throws -> String {
        steps.append("answer")
        try await beforeAnswer?()
        return "local-answer"
    }

    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func close() {
        closed = true
        closure.continuation.finish()
    }

    private enum UnexpectedCall: Error {
        case addSharedDisplayTrack, createDataChannel, makeOffer
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedControllerAnswerNotifiesHost() async throws {
    struct BadAnswer: Error {}
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    fixture.peer.beforeAnswer = { throw BadAnswer() }
    try await fixture.startSession()
    try await fixture.connection.deliver(SignalingMessage(.offer(sessionID: "session-1", sdp: "invalid")))
    var closure = fixture.peer.closure.stream.makeAsyncIterator()
    _ = await closure.next()
    #expect(fixture.controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.connection.sent.last == SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .networkInterrupted)))
}

@Test(.timeLimit(.minutes(1))) @MainActor func remoteEndClosesControllerWhileAnswerIsPending() async throws {
    let fixture = try await ControllerFixture()
    let answering = AsyncStream.makeStream(of: Void.self)
    let release = AsyncStream.makeStream(of: Void.self)
    defer {
        release.continuation.finish()
        fixture.connection.finish()
    }
    fixture.peer.beforeAnswer = {
        answering.continuation.yield()
        for await _ in release.stream { break }
    }
    try await fixture.startSession()
    let offer = Task {
        try await fixture.connection.deliver(SignalingMessage(.offer(sessionID: "session-1", sdp: "remote-offer")))
    }
    var pending = answering.stream.makeAsyncIterator()
    _ = await pending.next()
    // Release the fake eventually so a blocked signaling reader fails the test without hanging it.
    let deadline = Task {
        try await Task.sleep(for: .seconds(2))
        release.continuation.finish()
    }
    defer { deadline.cancel() }
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
    #expect(fixture.controller.state == .disconnected(.hostDisconnected))
    #expect(fixture.peer.closed)
    #expect(!fixture.connection.sent.contains { $0.kind == .answer })
    release.continuation.finish()
    try await offer.value
    try #require(await fixture.controller.requestSession(with: fixture.host))
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerReportsPathsAndDisconnectReasons() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    for reason in [DisconnectReason.networkInterrupted, .peerEnded, .hostDisconnected] {
        try await fixture.startSession()
        #expect(fixture.controller.state == .connecting)
        await fixture.peer.onPathChange?(.direct)
        #expect(fixture.controller.state == .direct)
        switch reason {
        case .networkInterrupted: await fixture.peer.onPathChange?(.failed)
        case .peerEnded: await fixture.controller.disconnect()
        default:
            try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: reason)))
        }
        #expect(fixture.controller.state == .disconnected(reason))
        if reason != .hostDisconnected {
            #expect(fixture.connection.sent.last == SignalingMessage(.sessionEnded(sessionID: "session-1", reason: reason)))
        }
    }
    try #require(await fixture.controller.requestSession(with: fixture.host))
    try await fixture.connection.deliver(SignalingMessage(.sessionRejected(reason: .hostBusy)))
    #expect(fixture.controller.state == .disconnected(.hostBusy))
}

@Test(.timeLimit(.minutes(1))) @MainActor func duplicateWebRTCFailuresEndControllerSessionOnce() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let reportPath = try #require(fixture.peer.onPathChange)
    await reportPath(.direct)
    #expect(fixture.controller.state == .direct)

    let overallFailure = Task { await reportPath(.failed) }
    await reportPath(.failed)
    await overallFailure.value
    #expect(fixture.controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.peer.closed)
    #expect(fixture.connection.sent.filter { $0.kind == .sessionEnded } == [
        SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .networkInterrupted)),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func closingWindowBeforeSessionStartEndsLateSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try #require(await fixture.controller.requestSession(with: fixture.host))
    await fixture.controller.disconnect()
    try await fixture.connection.deliver(SignalingMessage(.sessionStarted(sessionID: "late", iceServers: [])))
    #expect(fixture.controller.state == .disconnected(.peerEnded))
    #expect(fixture.connection.sent.last == SignalingMessage(.sessionEnded(sessionID: "late", reason: .peerEnded)))
    try #require(await fixture.controller.requestSession(with: fixture.host))
}
