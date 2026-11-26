import CoreVideo
import Foundation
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
@MainActor private func hostReleasesKeysAndModifiersWhenInputEnds(trigger: ReleaseTrigger) async throws {
    let peer = OfferPeer()
    let release = AsyncStream.makeStream(of: Void.self)
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), injectKey: { event in
        posted.append(event)
        if event.virtualKey == 0x37, !event.isDown { release.continuation.yield() }
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    deliver(.message(InputMessage(1, .keyDown("MetaLeft"))))
    deliver(.message(InputMessage(2, .keyDown("ShiftRight"))))
    deliver(.message(InputMessage(3, .keyDown("ArrowLeft"))))
    #expect(await echoIDs(through: 3, from: peer.echoes.stream) == [1, 2, 3])

    switch trigger {
    case .releaseAll:
        deliver(.message(InputMessage(4, .releaseAll)))
        #expect(await echoIDs(through: 4, from: peer.echoes.stream) == [4])
    case .channelClose:
        deliver(.closed)
        deliver(.message(InputMessage(4, .keyDown("KeyA"))))
        let completed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var releases = release.stream.makeAsyncIterator()
                return await releases.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
        #expect(completed)
    case .sessionEnd:
        try await host.receive(SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .controllerDisconnected)))
    }

    #expect(posted.map(\.virtualKey) == [0x37, 0x3C, 0x7B, 0x7B, 0x3C, 0x37])
    #expect(posted.map(\.isDown) == [true, true, true, false, false, false])
    let shortcutFlags: CGEventFlags = [.maskCommand, .maskShift]
    #expect(posted.map { $0.flags.intersection(shortcutFlags) } == [
        .maskCommand, shortcutFlags, shortcutFlags, shortcutFlags, .maskCommand, [],
    ])
    await host.close()
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func hostReleasesKeysFromThePreviousSessionWhenInjectionRecovers(waitWhileIdle: Bool) async throws {
    let peer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let host = HostSessionEngine(capture: Capture(), injectKey: keyboard.post,
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("MetaLeft"))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    keyboard.permitted = false
    await host.close()
    #expect(keyboard.posted.map(\.isDown) == [true])
    keyboard.permitted = true

    if waitWhileIdle {
        let released = keyboard.released.stream
        let completed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var releases = released.makeAsyncIterator()
                return await releases.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
        #expect(completed)
    }

    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-2", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 1, from: peer.echoes.stream) == [1])
    #expect(keyboard.posted.map(\.virtualKey) == [0x37, 0x37, 0x00])
    #expect(keyboard.posted.map(\.isDown) == [true, false, true])
    #expect(keyboard.posted.last?.flags.contains(.maskCommand) == false)
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostIgnoresUnpairedAndDuplicateKeysAndPreservesModifierSides() async throws {
    let peer = OfferPeer()
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), injectKey: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let deliver = try #require(peer.onInput)
    let inputs: [InputMessage] = [
        InputMessage(1, .keyUp("MetaLeft")),
        InputMessage(2, .keyDown("Unidentified")),
        InputMessage(3, .keyDown("MetaRight", repeatKey: true)),
        InputMessage(4, .keyDown("MetaLeft")),
        InputMessage(4, .keyDown("KeyA")),
        InputMessage(5, .keyDown("MetaRight")),
        InputMessage(6, .keyUp("MetaLeft")),
        InputMessage(7, .keyDown("KeyA")),
        InputMessage(8, .keyUp("MetaRight")),
        InputMessage(9, .keyUp("KeyA")),
    ]
    for message in inputs { deliver(.message(message)) }
    #expect(await echoIDs(through: 9, from: peer.echoes.stream) == [4, 5, 6, 7, 8, 9])
    #expect(posted.map(\.virtualKey) == [0x37, 0x36, 0x37, 0x00, 0x36, 0x00])
    #expect(posted.map { $0.flags.contains(.maskCommand) } == [true, true, true, true, false, false])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostInjectsMediaKeysAndReleasesThemWithOtherKeys() async throws {
    let peer = OfferPeer()
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), injectKey: { event in
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("F8"))))
    peer.onInput?(.message(InputMessage(2, .keyDown("MediaPlayPause"))))
    peer.onInput?(.message(InputMessage(3, .keyDown("AudioVolumeUp"))))
    peer.onInput?(.message(InputMessage(4, .keyDown("AudioVolumeUp", repeatKey: true))))
    peer.onInput?(.message(InputMessage(5, .releaseAll)))
    #expect(await echoIDs(through: 5, from: peer.echoes.stream) == [1, 2, 3, 4, 5])

    #expect(posted.map(\.code) == [
        "F8", "MediaPlayPause", "AudioVolumeUp", "AudioVolumeUp", "AudioVolumeUp", "MediaPlayPause", "F8",
    ])
    #expect(posted.map(\.virtualKey) == [0x64, nil, 0x48, 0x48, 0x48, nil, 0x64])
    #expect(posted.map(\.isDown) == [true, true, true, true, false, false, false])
    #expect(posted.map(\.isRepeat) == [false, false, false, true, false, false, false])
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func failedKeyUpDoesNotModifyLaterInput() async throws {
    let peer = OfferPeer()
    var rejectControlUpOnce = true
    var posted: [PostedKeyEvent] = []
    let host = HostSessionEngine(capture: Capture(), injectKey: { event in
        if event.virtualKey == 0x3B, !event.isDown, rejectControlUpOnce {
            rejectControlUpOnce = false
            return false
        }
        posted.append(event)
        return true
    }, makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    peer.onInput?(.message(InputMessage(1, .keyDown("ControlLeft"))))
    peer.onInput?(.message(InputMessage(2, .keyUp("ControlLeft"))))
    peer.onInput?(.message(InputMessage(3, .keyDown("KeyA"))))
    #expect(await echoIDs(through: 3, from: peer.echoes.stream).last == 3)
    #expect(posted.map(\.virtualKey) == [0x3B, 0x3B, 0x00])
    #expect(posted.last?.flags.contains(.maskControl) == false)
    await host.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostInjectsAndReleasesUnidentifiedKeysByTheirNativeIdentity() async throws {
    let peer = OfferPeer()
    let keyboard = RecordingKeyboardInjector()
    let host = HostSessionEngine(capture: Capture(), injectKey: keyboard.post,
                                 makePeer: { _, _ in peer }, send: { _ in })
    try await host.receive(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    let auxiliary = PhysicalKey(macOSKey: .init(.auxiliary, 23))
    let virtual = PhysicalKey(macOSKey: .init(.virtual, 200))
    peer.onInput?(.message(InputMessage(1, .keyDown(auxiliary))))
    peer.onInput?(.message(InputMessage(2, .keyDown(virtual))))
    peer.onInput?(.message(InputMessage(3, .keyUp(auxiliary))))
    peer.onInput?(.message(InputMessage(4, .releaseAll)))
    #expect(await echoIDs(through: 4, from: peer.echoes.stream) == [1, 2, 3, 4])
    #expect(keyboard.posted.map(\.auxiliaryKey) == [23, nil, 23, nil])
    #expect(keyboard.posted.map(\.virtualKey) == [nil, 200, nil, 200])
    #expect(keyboard.posted.map(\.isDown) == [true, true, false, false])
    await host.close()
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

@MainActor private final class RecordingKeyboardInjector {
    var permitted = true
    private(set) var posted: [PostedKeyEvent] = []
    let released = AsyncStream.makeStream(of: Void.self)

    func post(_ event: PostedKeyEvent) -> Bool {
        guard permitted else { return false }
        posted.append(event)
        if !event.isDown { released.continuation.yield() }
        return true
    }
}

@MainActor private final class OfferPeer: SessionPeer {
    let video = VideoSink()
    var channelLabels: [String] = []
    var steps: [String] = []
    let localCandidates: AsyncStream<ICECandidate>
    var onInput: ((InputChannelEvent) -> Void)?
    let hasInputBufferCapacity = true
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
    let displayBounds: CGRect? = CGRect(x: -400, y: 50, width: 800, height: 450)
    private let beforeStopping: @MainActor () async -> Void

    init(beforeStopping: @escaping @MainActor () async -> Void = {}) {
        self.beforeStopping = beforeStopping
    }

    func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        self.sink = sink
    }

    func stop() async {
        await beforeStopping()
        sink = nil
    }
}
