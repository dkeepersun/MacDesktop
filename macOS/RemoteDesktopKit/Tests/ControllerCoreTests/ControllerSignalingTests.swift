import AppKit
import ControllerCore
import CoreVideo
import Foundation
import HostCore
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

    try await second.deliver(SignalingMessage(.deviceList([host])))
    controller.connect(to: "second")
    #expect(controller.hosts == [host])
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

    init(accessibilityGranted: @escaping () -> Bool = { true }) async throws {
        controller = ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { [peer] _, _ in peer },
            accessibilityGranted: accessibilityGranted, makeConnection: { [connection] _ in connection }
        )
        controller.connect(to: "server")
        try await connection.waitForRegistration()
        try await connection.deliver(SignalingMessage(.deviceList([host])))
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

@Test(.timeLimit(.minutes(1))) @MainActor func controllerListsOnlineAndOfflineHosts() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let offlineHost = Device(role: .host, name: "Offline", installationID: "mini-2", online: false)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([
        fixture.host,
        offlineHost,
        Device(role: .controller, name: "MacBook", installationID: "install-1", online: true),
    ])))
    #expect(fixture.controller.hosts == [fixture.host, offlineHost])
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostStaysListedAndCanStartAnotherSessionAfterReregistering() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let controller = fixture.controller
    let connection = fixture.connection
    let host = fixture.host
    let offlineHost = Device(role: .host, name: host.name, installationID: host.installationID, online: false)
    let request = SignalingMessage(.sessionRequest(hostInstallationID: host.installationID))

    #expect(controller.hosts == [host])
    try await fixture.startSession()

    try await connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostDisconnected)))
    try await connection.deliver(SignalingMessage(.deviceList([offlineHost])))
    #expect(controller.hosts == [offlineHost])
    #expect(try await !controller.requestSession(with: offlineHost))
    #expect(try await !controller.requestSession(with: host))
    #expect(controller.state == .disconnected(.hostDisconnected))
    #expect(connection.sent.filter { $0.kind == .sessionRequest } == [request])

    try await connection.deliver(SignalingMessage(.deviceList([host])))
    #expect(controller.hosts == [host])
    try #require(await controller.requestSession(with: host))
    #expect(connection.sent.filter { $0.kind == .sessionRequest } == [request, request])
}

@Test(.timeLimit(.minutes(1))) @MainActor func selectingHostRequestsItsSessionOnce() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let other = Device(role: .host, name: "Other", installationID: "mini-3", online: true)
    try await fixture.connection.deliver(SignalingMessage(.deviceList([fixture.host, other])))
    #expect(try await fixture.controller.requestSession(with: fixture.host))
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

@Test(.timeLimit(.minutes(1))) @MainActor func signalingEndAllowsRegistrationAndNewSessionAtSameAddress() async throws {
    let first = FakeSignalingConnection()
    let restored = FakeSignalingConnection()
    var connections = [first, restored]
    let firstPeer = AnswerPeer()
    let newPeer = AnswerPeer()
    var peers = [firstPeer, newPeer]
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)
    let controller = ControllerSessionEngine(
        name: "MacBook", installationID: "install-1",
        makePeer: { _, _ in peers.removeFirst() },
        makeConnection: { address in
            #expect(address == "server")
            return connections.isEmpty ? nil : connections.removeFirst()
        }
    )
    defer {
        first.finish()
        restored.finish()
    }

    controller.connect(to: "server")
    try await first.waitForRegistration()
    try await first.deliver(SignalingMessage(.deviceList([host])))
    try #require(await controller.requestSession(with: host))
    try await first.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    first.finish()
    var closure = firstPeer.closure.stream.makeAsyncIterator()
    _ = await closure.next()
    #expect(controller.state == .disconnected(.networkInterrupted))
    #expect(controller.hosts.isEmpty)
    #expect(try await !controller.requestSession(with: host))

    controller.name = "改名后的控制端"
    controller.connect(to: "server")
    try await restored.waitForRegistration()
    #expect(restored.sent == [SignalingMessage(.registerController(name: "改名后的控制端", installationID: "install-1"))])
    try await restored.deliver(SignalingMessage(.deviceList([host])))
    #expect(controller.hosts == [host])

    try #require(await controller.requestSession(with: host))
    #expect(restored.sent.last == SignalingMessage(.sessionRequest(hostInstallationID: "mini-1")))
    try await restored.deliver(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    let reportPath = try #require(newPeer.onPathChange)
    await reportPath(.direct)
    #expect(controller.state == .direct)
}

@Test(.timeLimit(.minutes(1))) @MainActor func savingSameAddressWhileConnectedKeepsTheRegistrationAndSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let reportPath = try #require(fixture.peer.onPathChange)
    await reportPath(.direct)

    fixture.controller.name = "设置中的新名称"
    fixture.controller.connect(to: "server")
    fixture.controller.connect(to: "server")

    #expect(fixture.controller.state == .direct)
    #expect(fixture.controller.hosts == [fixture.host])
    #expect(!fixture.peer.closed)
    #expect(try await fixture.controller.requestSession(with: fixture.host))
    #expect(fixture.connection.sent == [
        SignalingMessage(.registerController(name: "MacBook", installationID: "install-1")),
        SignalingMessage(.sessionRequest(hostInstallationID: "mini-1")),
    ])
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

@MainActor private final class AnswerPeer: ControllerSessionPeer {
    var onCursor: ((CursorShape) -> Void)?
    var steps: [String] = []
    let closure = AsyncStream.makeStream(of: Void.self)
    private(set) var closed = false
    var beforeAnswer: (() async throws -> Void)?
    var onPathChange: PeerPathHandler?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var canSendMouseMove = true
    var rejectOnce: InputMessage.Action?
    var forwardInput: ((InputMessage) -> Void)?
    private let inputMessages = AsyncStream.makeStream(of: InputMessage.self)
    private(set) var inputSent: [InputMessage] = []

    func sendInput(_ message: InputMessage) -> Bool {
        if rejectOnce == message.action {
            rejectOnce = nil
            return false
        }
        inputSent.append(message)
        inputMessages.continuation.yield(message)
        forwardInput?(message)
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
    let largeImage = try largeCursorImage()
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

@Test(.timeLimit(.minutes(1))) @MainActor func mouseReleasesAndEchoesWhileLargeCursorIsBackpressured() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    controller.setPointerOverVideo(true)

    var receiver = InputChannelReceiver()
    let echoes = AsyncStream.makeStream(of: InputMessage.self)
    var receivedCursor: CursorShape?
    let hostPeer = BufferedHostPeer { frame in
        switch receiver.receive(frame) {
        case .input(let message):
            fixture.peer.onInput?(.message(message))
            echoes.continuation.yield(message)
        case .cursor(let shape):
            receivedCursor = shape
            fixture.peer.onCursor?(shape)
        case nil: break
        }
    }
    fixture.peer.forwardInput = { [weak hostPeer] message in hostPeer?.onInput?(.message(message)) }
    let capture = InputTestCapture()
    var posted: [PostedMouseEvent.Kind] = []
    let host = HostSessionEngine(capture: capture, access: GrantedHostPermissionAccess(), inject: { event in
        posted.append(event.kind)
        return true
    }, cursorSource: capture, makePeer: { _, _ in hostPeer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let sample = try #require(capture.sample)
    let shape = CursorShape(hash: "large", hotSpotX: 12, hotSpotY: 30, image: try largeCursorImage())
    let sending = Task { await sample(shape) }
    defer { sending.cancel() }
    var backpressure = hostPeer.backpressure.stream.makeAsyncIterator()
    try #require(await backpressure.next() != nil)

    let picture = CGRect(x: 0, y: 0, width: 200, height: 100)
    let point = CGPoint(x: 100, y: 50)
    controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.peer.rejectOnce = .up(.left, 1, CGPoint(x: 0.5, y: 0.5))
    controller.mouse(.up(.left, 1), at: point, in: picture)
    controller.mouse(.down(.right, 1), at: point, in: picture)
    controller.releaseInput()
    var returned = echoes.stream.makeAsyncIterator()
    for id: UInt64 in 1...4 {
        #expect(await returned.next() == InputMessage(id, .echo))
    }
    #expect(posted == [.down(.left), .up(.left), .down(.right), .up(.right)])
    #expect(controller.videoCursor == nil)

    hostPeer.drain()
    await sending.value
    #expect(receivedCursor == shape)
    let cursor = try #require(controller.videoCursor)
    #expect(cursor.image.size == NSSize(width: 256, height: 256))
    #expect(cursor.hotSpot == NSPoint(x: 12, y: 30))
    await host.close()
}

private func largeCursorImage() throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 1024, bitsPerPixel: 32
    ))
    let pixels = try #require(bitmap.bitmapData)
    pixels.update(repeating: 255, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    return try #require(bitmap.tiffRepresentation(using: .none, factor: 1))
}

@Test(.timeLimit(.minutes(1))) @MainActor func networkFailureEndsCursorSyncAndNextSessionSendsImageAgain() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    fixture.controller.setPointerOverVideo(true)
    let capture = InputTestCapture()
    var received: [CursorShape] = []
    func makeHostPeer() -> BufferedHostPeer {
        var receiver = InputChannelReceiver()
        let peer = BufferedHostPeer { frame in
            guard case let .cursor(shape) = receiver.receive(frame) else { return }
            received.append(shape)
            fixture.peer.onCursor?(shape)
        }
        peer.drain()
        return peer
    }
    let first = makeHostPeer()
    let second = makeHostPeer()
    var peers = [first, second]
    let host = HostSessionEngine(capture: capture, access: GrantedHostPermissionAccess(), cursorSource: capture, makePeer: { _, _ in peers.removeFirst() }) {
        if $0.kind == .sessionEnded { try await fixture.connection.deliver($0) }
    }
    let image = try #require(smallCursorPNG)
    let arrow = CursorShape(hash: "arrow", hotSpotX: 0, hotSpotY: 1, image: image)

    try await fixture.startSession()
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let reportPath = try #require(first.onPathChange)
    await reportPath(.direct)
    await fixture.peer.onPathChange?(.direct)
    let sample = try #require(capture.sample)
    await sample(arrow)
    #expect(host.state == .direct)
    #expect(fixture.controller.state == .direct)
    #expect(fixture.controller.videoCursor?.hotSpot == NSPoint(x: 0, y: 1))

    await reportPath(.failed)
    #expect(host.state == .disconnected(.networkInterrupted))
    #expect(fixture.controller.state == .disconnected(.networkInterrupted))
    #expect(fixture.controller.videoCursor == nil)
    #expect(capture.sample == nil)

    try #require(await fixture.controller.requestSession(with: fixture.host))
    let next = SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: []))
    try await fixture.connection.deliver(next)
    try await host.receive(next)
    await sample(CursorShape(hash: "arrow", hotSpotX: 1, hotSpotY: 0, image: image))
    #expect(fixture.controller.videoCursor == nil)

    let newSample = try #require(capture.sample)
    await newSample(arrow)
    #expect(received == [arrow, arrow])
    #expect(fixture.controller.videoCursor?.hotSpot == NSPoint(x: 0, y: 1))
    await host.close()
}

@MainActor private final class BufferedHostPeer: HostSessionPeer {
    var onPathChange: PeerPathHandler?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    let canSendMouseMove = true
    let backpressure = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    private let receive: (Data) -> Void
    private let limit: UInt64 = 256 * 1024
    private var buffered: UInt64 = 192 * 1024
    private var holdsWrites = true

    init(receive: @escaping (Data) -> Void) { self.receive = receive }

    func sendInput(_ message: InputMessage) -> Bool {
        guard let frame = try? JSONEncoder().encode(message) else { return false }
        return write(frame)
    }

    func sendCursor(_ shape: CursorShape) async -> Bool {
        await shape.send(bufferedAmount: {
            if buffered > 224 * 1024 { backpressure.continuation.yield() }
            return buffered
        }, write: write)
    }

    private func write(_ frame: Data) -> Bool {
        let size = UInt64(frame.count)
        guard buffered + size <= limit else { return false }
        if holdsWrites { buffered += size }
        receive(frame)
        return true
    }

    func drain() {
        holdsWrites = false
        buffered = 0
    }

    func addSharedDisplayTrack() throws -> any SharedDisplayVideoSink { InputTestVideoSink() }
    func createDataChannel(label: String) throws {}
    func makeOffer() async throws -> String { "local-offer" }
    func makeAnswer() async throws -> String { "local-answer" }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func close() {}
}

@MainActor private final class InputTestCapture: DisplayCapture, CursorSource {
    var mainDisplay: SharedDisplayConfiguration? = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 800, height: 450), pixelSize: CGSize(width: 800, height: 450)
    )
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    func checkScreenRecording() async throws {}
    let displayBounds: CGRect? = CGRect(x: 0, y: 0, width: 800, height: 450)
    private(set) var sample: ((CursorShape) async -> Void)?

    func start(displayID: CGDirectDisplayID, sendingTo sink: any SharedDisplayVideoSink) async throws {}
    func stop() async {}
    func start(_ sample: @escaping (CursorShape) async -> Void) { self.sample = sample }
    func stop() { sample = nil }
}

private final class InputTestVideoSink: SharedDisplayVideoSink {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64) {}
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

@Test(.timeLimit(.minutes(1))) @MainActor func controllerDisplaysSharedDisplayChangeAndCanRequestAnotherSession() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    await fixture.peer.onPathChange?(.direct)
    let sent = fixture.connection.sent

    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .sharedDisplayChanged)))

    #expect(fixture.controller.state.label == "已断开（共享显示器已变化）")
    #expect(fixture.peer.closed)
    #expect(fixture.connection.sent == sent)
    try #require(await fixture.controller.requestSession(with: fixture.host))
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

@Test(.timeLimit(.minutes(1))) @MainActor func missingAccessibilityOnlyDisablesKeyboardCapture() async throws {
    var granted = false
    let fixture = try await ControllerFixture(accessibilityGranted: { granted })
    defer { fixture.connection.finish() }
    #expect(fixture.controller.keyboardCaptureUnavailableReason == "未授予辅助功能权限，键盘捕获不可用。")
    granted = true
    #expect(fixture.controller.keyboardCaptureUnavailableReason == nil)
}

@Test(.timeLimit(.minutes(1))) @MainActor func missingAccessibilityAllowsSessionRequest() async throws {
    let fixture = try await ControllerFixture(accessibilityGranted: { false })
    defer { fixture.connection.finish() }
    #expect(try await fixture.controller.requestSession(with: fixture.host))
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostPermissionDenialExplainsSessionEnd() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostAccessibilityMissing)))
    #expect(fixture.controller.hostPermissionError == "主机缺少辅助功能权限。")
}

@Test(.timeLimit(.minutes(1))) @MainActor func retryClearsPreviousHostPermissionError() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    try await fixture.connection.deliver(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .hostAccessibilityMissing)))
    try #require(fixture.controller.hostPermissionError != nil)
    try await fixture.startSession()
    #expect(fixture.controller.hostPermissionError == nil)
}

@MainActor private final class GrantedHostPermissionAccess: HostPermissionAccess {
    let screenRecordingGranted = true
    var accessibilityGranted = true
    func requestAuthorization(_ permission: PrivacySettings) {}
    func openSettings(_ url: URL) {}
}

@Test(.timeLimit(.minutes(1)))
@MainActor func controllerShowsHostPermissionRejectionAndThenTheNextSessionEnd() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    let access = GrantedHostPermissionAccess()
    access.accessibilityGranted = false
    let host = HostSessionEngine(
        capture: InputTestCapture(), access: access, makePeer: { _, _ in BufferedHostPeer { _ in } }
    ) { message in
        if message.kind == .sessionEnded { try await fixture.connection.deliver(message) }
    }

    try await fixture.startSession()
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    #expect(fixture.controller.state == .disconnected(.hostAccessibilityMissing))
    #expect(fixture.controller.state.label == "已断开（主机缺少辅助功能权限）")
    #expect(fixture.controller.hostPermissionError == "主机缺少辅助功能权限。")

    access.accessibilityGranted = true
    try #require(await fixture.controller.requestSession(with: fixture.host))
    let next = SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: []))
    try await fixture.connection.deliver(next)
    try await host.receive(next)
    #expect(fixture.controller.hostPermissionError == nil)
    await host.disconnect()
    #expect(fixture.controller.state == .disconnected(.peerEnded))
    #expect(fixture.controller.state.label == "已断开（会话已结束）")
    #expect(fixture.controller.hostPermissionError == nil)
}
