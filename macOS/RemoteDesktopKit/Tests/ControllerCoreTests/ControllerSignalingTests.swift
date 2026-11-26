import AppKit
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

@MainActor private final class AnswerPeer: ControllerSessionPeer {
    var onCursor: ((CursorShape) -> Void)?
    var steps: [String] = []
    let closure = AsyncStream.makeStream(of: Void.self)
    private(set) var closed = false
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }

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
}

private let smallCursorPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNgYGD4zwAFYAYAEv8B/8j9TtUAAAAASUVORK5CYII=")

@Test(.timeLimit(.minutes(1))) @MainActor func controllerAppliesCachedCursorOnlyOverVideo() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let send = try #require(fixture.peer.onCursor)
    fixture.controller.setPointerOverVideo(true)
    send(CursorShape(hash: "unknown", hotSpotX: 0, hotSpotY: 0))
    #expect(fixture.controller.videoCursor == nil)
    fixture.controller.setPointerOverVideo(false)
    let bitmap = try #require(smallCursorPNG)
    send(CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 1, image: bitmap))
    #expect(fixture.controller.videoCursor == nil)
    fixture.controller.setPointerOverVideo(true)
    let first = try #require(fixture.controller.videoCursor)
    #expect(first.hotSpot == CGPoint(x: 0, y: 1))
    fixture.controller.setPointerOverVideo(false)
    send(CursorShape(hash: "arrow", hotSpotX: 1, hotSpotY: 0))
    #expect(fixture.controller.videoCursor == nil)
    fixture.controller.setPointerOverVideo(true)
    let second = try #require(fixture.controller.videoCursor)
    #expect(second.image.tiffRepresentation == first.image.tiffRepresentation)
    #expect(second.hotSpot == CGPoint(x: 1, y: 0))
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    send(CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 0, image: bitmap))
    #expect(fixture.controller.videoCursor == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func largeCursorThenArrowApplyOnTheSameChannel() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    fixture.controller.setPointerOverVideo(true)
    let deliver = try #require(fixture.peer.onCursor)
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 1024, bitsPerPixel: 32
    ))
    let pixels = try #require(bitmap.bitmapData)
    pixels.update(repeating: 255, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    let largeImage = try #require(bitmap.tiffRepresentation(using: .none, factor: 1))
    let arrowImage = try #require(smallCursorPNG)
    let arrow = CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 1, image: arrowImage)
    let large = CursorShape(hash: "large", hotSpotX: 12, hotSpotY: 30, image: largeImage)
    #expect(try JSONEncoder().encode(large).count > 262_144)
    var queued: UInt64 = 0
    var drains = 0
    var channelOpen = true
    var receiver = CursorShapeReceiver()
    var received: [CursorShape] = []
    let inputEcho = Data(#"{"type":"inputEcho","eventID":4}"#.utf8)
    func transmit(_ frame: Data) -> Bool {
        guard channelOpen else { return false }
        guard frame.count <= 262_144, queued + UInt64(frame.count) <= 262_144 else {
            channelOpen = false
            return false
        }
        queued += UInt64(frame.count)
        Task { @MainActor in
            if drains == 0 { #expect(receiver.receive(inputEcho) == nil) }
            queued = 0
            drains += 1
        }
        if let shape = receiver.receive(frame) {
            received.append(shape)
            deliver(shape)
        }
        return true
    }

    // A write rejected mid-image leaves an incomplete transfer. A retry starts at offset zero.
    var writes = 0
    let interrupted = await large.send(bufferedAmount: { queued }) { frame in
        writes += 1
        return writes == 1 && transmit(frame)
    }
    #expect(!interrupted)
    #expect(fixture.controller.videoCursor == nil)

    #expect(await large.send(bufferedAmount: { queued }, write: transmit))
    #expect(drains > 0)
    let first = try #require(fixture.controller.videoCursor)
    #expect(first.image.size == NSSize(width: 256, height: 256))
    #expect(first.hotSpot == NSPoint(x: 12, y: 30))
    #expect(await arrow.send(bufferedAmount: { queued }, write: transmit))
    let second = try #require(fixture.controller.videoCursor)
    #expect(second.image.size == NSSize(width: 2, height: 2))
    #expect(second.hotSpot == NSPoint(x: 0, y: 1))
    #expect(received == [large, arrow])
    #expect(channelOpen)
}
