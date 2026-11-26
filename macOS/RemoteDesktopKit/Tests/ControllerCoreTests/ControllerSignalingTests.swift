import ControllerCore
import RemoteCore
import Testing
import Foundation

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

    init(cursorDisplay: any CursorDisplay = FakeCursorDisplay()) async throws {
        controller = ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { [peer] _, _ in peer }, cursorDisplay: cursorDisplay,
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
    var onCursorShape: ((CursorShape) -> Void)?
    func sendCursorShape(_ shape: CursorShape) -> Bool { false }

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

@Test(.timeLimit(.minutes(1))) @MainActor func controllerResolvesCursorReferencesOnlyWithinSessionVideo() async throws {
    let display = FakeCursorDisplay()
    let fixture = try await ControllerFixture(cursorDisplay: display)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let image = Data([1, 2])
    let shape = CursorShape(image: image, hotSpotX: 0, hotSpotY: 1)
    let controller = fixture.controller
    let deliver = try #require(fixture.peer.onCursorShape)
    controller.setPointerInsideVideo(true)
    deliver(shape.reference)
    #expect(display.hotSpot == nil)
    deliver(shape)
    #expect(display.hotSpot == CGPoint(x: 0, y: 1))
    let moved = CursorShape(image: image, hotSpotX: 1, hotSpotY: 0)
    deliver(moved.reference)
    #expect(display.prepared == [image])
    #expect(display.hotSpot == CGPoint(x: 1, y: 0))
    controller.setPointerInsideVideo(false)
    #expect(display.hotSpot == nil)
    deliver(shape.reference)
    #expect(display.hotSpot == nil)
    controller.setPointerInsideVideo(true)
    #expect(display.hotSpot == CGPoint(x: 0, y: 1))
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
    #expect(display.hotSpot == nil)
    try await fixture.startSession()
    deliver(shape)
    fixture.peer.onCursorShape?(shape.reference)
    #expect(display.hotSpot == nil)
}

@MainActor private final class FakeCursorDisplay: CursorDisplay {
    var prepared: [Data] = []
    var hotSpot: CGPoint?

    func prepareImage(_ data: Data) -> ApplyCursorImage? {
        prepared.append(data)
        return { self.hotSpot = $0 }
    }

    func restoreDefault() { hotSpot = nil }
}
