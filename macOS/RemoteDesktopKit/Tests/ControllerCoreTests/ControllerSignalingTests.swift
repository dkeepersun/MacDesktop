import Foundation
import ControllerCore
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

    controller.connect(to: "superseded")
    controller.connect(to: "second")
    #expect(controller.hosts.isEmpty)
    try await second.waitForRegistration()
    #expect(first.ended)
    #expect(peer.closed)
    #expect(second.sent == [SignalingMessage(.registerController(name: "MacBook", installationID: "install-1"))])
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

    private let onRun: @MainActor () -> Void

    init(onRun: @escaping @MainActor () -> Void = {}) {
        self.onRun = onRun
    }

    func send(_ message: SignalingMessage) async throws {
        sent.append(message)
    }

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
    #expect(fixture.controller.hosts.isEmpty)
    #expect(try await !fixture.controller.requestSession(with: fixture.host))
}

@MainActor private final class AnswerPeer: SessionPeer {
    var onInput: ((InputChannelEvent) -> Void)?
    var sentInput: [InputMessage] = []
    var rejectNextInput = false
    var canSendMouseMove = true
    func sendInput(_ message: InputMessage) -> Bool {
        if rejectNextInput { rejectNextInput = false; return false }
        sentInput.append(message)
        return true
    }

    var steps: [String] = []
    let closure = AsyncStream.makeStream(of: Void.self)
    private(set) var closed = false
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }

    func addSharedDisplayTrack() throws -> any SharedDisplayVideoSink { throw UnexpectedCall.addSharedDisplayTrack }
    func createDataChannel(label: String) throws { throw UnexpectedCall.createDataChannel }
    func makeOffer() async throws -> String { throw UnexpectedCall.makeOffer }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        #expect(type == .offer)
        steps.append(sdp)
    }

    func makeAnswer() async throws -> String {
        steps.append("answer")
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

@Test @MainActor func controllerSendsMouseWithinVideoOncePerFrame() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 25, width: 100, height: 50)
    controller.mouse(.move, at: .init(x: 10, y: 30), in: picture)
    controller.mouse(.move, at: .init(x: 25, y: 50), in: picture)
    controller.displayFrame()
    controller.displayFrame()
    controller.mouse(.down(.left, 1), at: .zero, in: picture)
    for event in [ControllerMouseEvent.down(.right, 2), .up(.right, 2)] {
        controller.mouse(event, at: .init(x: 50, y: 25), in: picture)
    }
    #expect(fixture.peer.sentInput == [
        InputMessage(1, .move(.init(x: 0.25, y: 0.5))),
        InputMessage(2, .down(.right, 2, .init(x: 0.5, y: 0))),
        InputMessage(3, .up(.right, 2, .init(x: 0.5, y: 0)))
    ])
}

@Test @MainActor func shortDragBeforeFramePrecedesMouseUp() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    fixture.controller.mouse(.down(.left, 1), at: .zero, in: picture)
    fixture.controller.mouse(.move, at: .init(x: 50, y: 50), in: picture)
    fixture.controller.mouse(.up(.left, 1), at: .init(x: 50, y: 50), in: picture)
    fixture.controller.displayFrame()
    let end = CGPoint(x: 0.5, y: 0.5)
    #expect(fixture.peer.sentInput == [
        InputMessage(1, .down(.left, 1, .zero)), InputMessage(2, .move(end)), InputMessage(3, .up(.left, 1, end))
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedFocusReleaseRetriesWithoutDisplayFrames() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    fixture.controller.mouse(.down(.right, 1), at: .zero, in: CGRect(x: 0, y: 0, width: 4, height: 4))
    fixture.peer.rejectNextInput = true
    fixture.controller.releaseInput()
    try await Task.sleep(for: .milliseconds(250))
    #expect(fixture.peer.sentInput.last == InputMessage(2, .releaseAll))
}

@Test @MainActor func closedChannelDiscardsQueuedAndSubsequentMouseInput() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 0, width: 100, height: 100)
    fixture.controller.mouse(.move, at: .zero, in: picture)
    fixture.peer.onInput?(.closed)
    fixture.controller.displayFrame()
    fixture.controller.mouse(.down(.left, 1), at: .zero, in: picture)
    fixture.controller.releaseInput()
    #expect(fixture.peer.sentInput.isEmpty)
}

@Test @MainActor func frameDeliversLatestMoveOnBothSidesOfButton() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 0, width: 2, height: 2)
    let middle = CGPoint(x: 1, y: 1)
    let normalized = CGPoint(x: 0.5, y: 0.5)
    fixture.controller.mouse(.move, at: .zero, in: picture)
    fixture.controller.mouse(.down(.left, 1), at: middle, in: picture)
    fixture.controller.mouse(.move, at: .zero, in: picture)
    fixture.controller.mouse(.move, at: middle, in: picture)
    fixture.controller.displayFrame()
    #expect(fixture.peer.sentInput == [
        InputMessage(1, .move(.zero)), InputMessage(2, .down(.left, 1, normalized)), InputMessage(3, .move(normalized))
    ])
}

@Test @MainActor func releasingInBlackBarFinishesOnlyThatDragAtEdge() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 20, y: 0, width: 100, height: 100)
    let center = CGPoint(x: 70, y: 50)
    for event in [ControllerMouseEvent.down(.left, 1), .down(.right, 2), .move] {
        fixture.controller.mouse(event, at: center, in: picture)
    }
    fixture.controller.mouse(.up(.right, 2), at: .init(x: 0, y: 50), in: picture)
    fixture.controller.mouse(.up(.left, 1), at: center, in: picture)
    fixture.controller.displayFrame()
    let midpoint = CGPoint(x: 0.5, y: 0.5)
    #expect(fixture.peer.sentInput == [
        InputMessage(1, .down(.left, 1, midpoint)), InputMessage(2, .down(.right, 2, midpoint)),
        InputMessage(3, .move(midpoint)), InputMessage(4, .up(.right, 2, .init(x: 0, y: 0.5))),
        InputMessage(5, .up(.left, 1, midpoint))
    ])
}

@Test @MainActor func busyChannelKeepsLatestMoveWithoutDelayingButtons() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 0, width: 2, height: 2)
    let controller = fixture.controller
    fixture.peer.canSendMouseMove = false
    controller.mouse(.move, at: .zero, in: picture)
    controller.displayFrame()
    controller.mouse(.down(.left, 1), at: .zero, in: picture)
    controller.mouse(.move, at: .zero, in: picture)
    controller.mouse(.up(.left, 1), at: .zero, in: picture)
    controller.releaseInput()
    controller.mouse(.move, at: .zero, in: picture)
    controller.displayFrame()
    controller.mouse(.move, at: .init(x: 1, y: 1), in: picture)
    controller.displayFrame()
    #expect(fixture.peer.sentInput == [
        InputMessage(1, .down(.left, 1, .zero)), InputMessage(2, .up(.left, 1, .zero)), InputMessage(3, .releaseAll)
    ])
    fixture.peer.canSendMouseMove = true
    controller.displayFrame()
    controller.displayFrame()
    #expect(fixture.peer.sentInput.count == 4)
    #expect(fixture.peer.sentInput.last == InputMessage(4, .move(.init(x: 0.5, y: 0.5))))
}

@Test @MainActor func rejectedMoveDoesNotSuppressButton() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 0, width: 2, height: 2)
    fixture.controller.mouse(.move, at: .zero, in: picture)
    fixture.peer.rejectNextInput = true
    fixture.controller.mouse(.down(.left, 1), at: .zero, in: picture)
    #expect(fixture.peer.sentInput == [InputMessage(1, .down(.left, 1, .zero))])
}
