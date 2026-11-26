import ControllerCore
import CoreGraphics
import Foundation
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

    init(keyboard: (any KeyboardEventTap)? = nil) async throws {
        controller = ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { [peer] _, _ in peer },
            makeConnection: { [connection] _ in connection }, keyboard: keyboard ?? FakeKeyboardTap()
        )
        controller.connect(to: "server")
        try await connection.waitForRegistration()
    }

    func startSession() async throws {
        try #require(await controller.requestSession(with: host))
        try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
    }

    func startFocusedSession(capturingKeyboard: Bool = true) async throws {
        try await startSession()
        controller.setSessionWindowFocused(true)
        peer.onInput?(.opened)
        controller.setKeyboardCapture(capturingKeyboard)
    }
}

@MainActor private final class FakeKeyboardTap: KeyboardEventTap {
    var permitted = true
    private var receive: (@MainActor (ControllerKeyEvent) -> Bool)?
    private(set) var interrupt: (@MainActor () -> Void)?

    func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor () -> Void
    ) -> Bool {
        guard permitted else { return false }
        receive = receiving
        interrupt = interrupted
        return true
    }

    func stop() {
        receive = nil
        interrupt = nil
    }

    func key(_ key: PhysicalKey, down: Bool = true, repeatKey: Bool = false, shortcutModifiers: Bool = false) -> Bool {
        receive?(ControllerKeyEvent(key: key, isDown: down, isRepeat: repeatKey,
                                    hasCaptureShortcutModifiers: shortcutModifiers)) ?? false
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func capturesAndForwardsPhysicalKeysOnlyInTheFocusedSession() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    controller.setSessionWindowFocused(true)
    #expect(!controller.keyboardCaptureAvailable)
    fixture.peer.onInput?(.opened)
    #expect(controller.keyboardCaptureAvailable)
    #expect(!controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))

    controller.setKeyboardCapture(true)
    #expect(controller.keyboardCaptureActive)
    #expect(keyboard.key("MetaRight"))
    #expect(keyboard.key("Tab"))
    #expect(keyboard.key("Tab", down: false))
    #expect(keyboard.key("MetaRight", down: false))

    controller.setSessionWindowFocused(false)
    #expect(!controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .keyDown("MetaRight")), InputMessage(2, .keyDown("Tab")),
        InputMessage(3, .keyUp("Tab")), InputMessage(4, .keyUp("MetaRight")),
        InputMessage(5, .releaseAll),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func captureShortcutStaysLocalAndReleasesKeysWhenTurningOff() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("MetaLeft"))
    #expect(keyboard.key("ControlRight"))
    #expect(keyboard.key("AltLeft"))
    #expect(keyboard.key("Escape", shortcutModifiers: true))
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("Escape", repeatKey: true, shortcutModifiers: true))
    #expect(keyboard.key("Escape", down: false, shortcutModifiers: true))
    #expect(!keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("MetaLeft"), .keyDown("ControlRight"), .keyDown("AltLeft"), .releaseAll,
    ])

    #expect(keyboard.key("Escape", shortcutModifiers: true))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("Escape", down: false, shortcutModifiers: true))
    #expect(keyboard.key("MetaLeft", down: false))
    #expect(keyboard.key("ControlRight", down: false))
    #expect(keyboard.key("AltLeft", down: false))
    #expect(keyboard.key("KeyA"))
    fixture.controller.setKeyboardCapture(false)
    #expect(keyboard.key("KeyA", down: false))
    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("MetaLeft"), .keyDown("ControlRight"), .keyDown("AltLeft"), .releaseAll,
        .keyDown("KeyA"), .releaseAll,
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func captureRequiresAccessibilityAndStopsWhenInputCloses() async throws {
    let keyboard = FakeKeyboardTap()
    keyboard.permitted = false
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(!fixture.controller.keyboardCaptureAvailable)
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.isEmpty)

    fixture.controller.setSessionWindowFocused(false)
    keyboard.permitted = true
    fixture.controller.setSessionWindowFocused(true)
    fixture.controller.setKeyboardCapture(true)
    #expect(keyboard.key("KeyA"))
    fixture.peer.onInput?(.closed)
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(!keyboard.key("KeyB"))
    #expect(fixture.peer.inputSent.map(\.action) == [.releaseAll, .keyDown("KeyA")])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func releaseDropsUnsentKeystrokesDuringBackpressure(losesFocus: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("MetaLeft"))
    fixture.peer.rejectOnce = .keyDown("KeyQ")
    #expect(keyboard.key("KeyQ"))
    fixture.peer.rejectOnce = .releaseAll
    if losesFocus {
        fixture.controller.setSessionWindowFocused(false)
    } else {
        fixture.controller.setKeyboardCapture(false)
    }

    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(2, .releaseAll))
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("MetaLeft")), InputMessage(2, .releaseAll)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func tapInterruptionReleasesKeysAndAllowsRecaptureWithoutRefocus() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("MetaLeft"))
    keyboard.interrupt?()
    #expect(!fixture.controller.keyboardCaptureActive)
    #expect(fixture.controller.keyboardCaptureAvailable)
    #expect(keyboard.key("Escape", shortcutModifiers: true))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown("MetaLeft"), .releaseAll, .keyDown("KeyA")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func repeatingEscapeCannotSendTheLocalShortcut() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    #expect(keyboard.key("Escape"))
    #expect(keyboard.key("Escape", repeatKey: true, shortcutModifiers: true))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(keyboard.key("Escape", down: false))
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown("Escape"), .keyUp("Escape")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func capturedVendorKeyDownsAndUpsKeepDistinctIdentities() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let first = PhysicalKey(macOSKey: .init(.auxiliary, 23))
    let second = PhysicalKey(macOSKey: .init(.virtual, 200))
    #expect(keyboard.key(first))
    #expect(keyboard.key(second))
    #expect(keyboard.key(first, down: false))
    #expect(keyboard.key(second, down: false))
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown(first), .keyDown(second), .keyUp(first), .keyUp(second)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func reliableInputBypassesTheMovementCapacityLimit() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let point = CGPoint(x: 0.25, y: 0.25)
    fixture.peer.hasInputBufferCapacity = false
    #expect(keyboard.key("ShiftLeft"))
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)

    let expected = [
        InputMessage(1, .keyDown("ShiftLeft")),
        InputMessage(2, .down(.left, 1, point)),
        InputMessage(3, .up(.left, 1, point)),
    ]
    #expect(fixture.peer.inputSent == expected)
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(fixture.peer.inputSent == expected)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func captureStopsAndReleasesSentInputAfterAReliableSendStalls(queuesKeys: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let point = CGPoint(x: 0.25, y: 0.25)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    #expect(keyboard.key("MetaLeft"))
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    fixture.peer.rejectedAction = .up(.left, 1, point)
    let blockedAt = ContinuousClock.now
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)
    fixture.controller.mouse(.down(.right, 1), at: point, in: picture)
    fixture.controller.mouse(.up(.right, 1), at: point, in: picture)
    if queuesKeys {
        #expect(keyboard.key("KeyQ"))
        #expect(keyboard.key("KeyQ", down: false))
        #expect(keyboard.key("MetaLeft", down: false))
    }
    #expect(fixture.controller.keyboardCaptureActive)
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(3, .releaseAll))
    #expect(blockedAt.duration(to: .now) >= .milliseconds(250))
    #expect(!fixture.controller.keyboardCaptureActive)
    fixture.peer.rejectedAction = nil
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .keyDown("MetaLeft")),
        InputMessage(2, .down(.left, 1, point)),
        InputMessage(3, .releaseAll),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func aLateRetryThatSucceedsKeepsCaptureActive() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    fixture.peer.rejectOnce = .keyDown("KeyA")
    #expect(keyboard.key("KeyA"))
    #expect(fixture.peer.inputSent.isEmpty)

    // Delay the main actor's retry after the channel's one-time refusal.
    func delayFrame() { Thread.sleep(forTimeInterval: 0.275) }
    delayFrame()
    fixture.controller.displayFrame()

    #expect(fixture.controller.keyboardCaptureActive)
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("KeyA"))])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func arrowRepeatKeepsItsPlaceDuringBriefBackpressure(alreadyQueued: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let point = CGPoint(x: 0.25, y: 0.25)
    let click: InputMessage.Action = .down(.left, 1, point)
    let repeatArrow: InputMessage.Action = .keyDown("ArrowDown", repeatKey: true)
    #expect(keyboard.key("ArrowDown"))
    if alreadyQueued {
        fixture.peer.acceptInput = false
        fixture.controller.mouse(.down(.left, 1), at: point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    } else {
        fixture.peer.rejectOnce = repeatArrow
    }

    #expect(keyboard.key("ArrowDown", repeatKey: true))
    #expect(fixture.peer.inputSent == [InputMessage(1, .keyDown("ArrowDown"))])
    fixture.peer.acceptInput = true
    #expect(keyboard.key("ArrowDown", down: false))
    #expect(fixture.controller.keyboardCaptureActive)
    let expected: [InputMessage.Action] = [.keyDown("ArrowDown")] + (alreadyQueued ? [click] : []) +
        [repeatArrow, .keyUp("ArrowDown")]
    #expect(fixture.peer.inputSent == expected.enumerated().map { InputMessage(UInt64($0.offset + 1), $0.element) })
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossCancelsClicksThatDependedOnAnUnsentModifierRelease() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    #expect(keyboard.key("MetaLeft"))

    fixture.peer.acceptInput = false
    #expect(keyboard.key("MetaLeft", down: false))
    fixture.controller.mouse(.down(.left, 1), at: CGPoint(x: 25, y: 25),
                             in: CGRect(x: 0, y: 0, width: 100, height: 100))
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)
    #expect(fixture.peer.inputSent.map(\.action) == [.keyDown("MetaLeft"), .releaseAll])
}

@Test(.timeLimit(.minutes(1))) @MainActor func draggedMoveKeepsTheModifierHeldWhenItOccurred() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.75, y: 0.75)
    #expect(keyboard.key("ShiftLeft"))
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.controller.mouse(.move, at: CGPoint(x: 0.5, y: 0.5), in: picture)
    fixture.controller.mouse(.move, at: end, in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))
    fixture.controller.displayFrame()
    fixture.controller.mouse(.up(.left, 1), at: end, in: picture)

    #expect(fixture.peer.inputSent.map(\.action) == [
        .keyDown("ShiftLeft"), .down(.left, 1, start), .move(end), .keyUp("ShiftLeft"), .up(.left, 1, end),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func escapeFollowsThePendingDragBeforeTheNextFrame() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.controller.mouse(.move, at: end, in: picture)
    #expect(keyboard.key("Escape"))

    #expect(fixture.peer.inputSent == [
        InputMessage(1, .down(.left, 1, start)),
        InputMessage(2, .move(end)),
        InputMessage(3, .keyDown("Escape")),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func eachModifierTransitionFollowsItsLatestMove(stalled: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let first = CGPoint(x: 0.5, y: 0.5)
    let latest = CGPoint(x: 0.75, y: 0.75)
    controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.hasInputBufferCapacity = false
    fixture.peer.acceptInput = !stalled
    controller.mouse(.move, at: first, in: picture)
    #expect(keyboard.key("ShiftLeft"))
    controller.mouse(.move, at: latest, in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))

    if stalled {
        #expect(fixture.peer.inputSent == [InputMessage(1, .down(.left, 1, start))])
        fixture.peer.acceptInput = true
        #expect(await fixture.peer.waitForInput(.keyUp("ShiftLeft")) == InputMessage(5, .keyUp("ShiftLeft")))
    }
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .down(.left, 1, start)), InputMessage(2, .move(first)),
        InputMessage(3, .keyDown("ShiftLeft")), InputMessage(4, .move(latest)), InputMessage(5, .keyUp("ShiftLeft")),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func shortDragKeepsItsMoveBeforeReleaseAndLaterHover(stalled: Bool) async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let controller = fixture.controller
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.5, y: 0.5)
    let hover = CGPoint(x: 0.75, y: 0.75)

    fixture.peer.acceptInput = !stalled
    controller.mouse(.down(.left, 1), at: start, in: picture)
    controller.mouse(.move, at: end, in: picture)
    controller.mouse(.up(.left, 1), at: end, in: picture)
    controller.mouse(.move, at: hover, in: picture)
    let down: InputMessage.Action = .down(.left, 1, start)
    let up: InputMessage.Action = .up(.left, 1, end)
    let drag: [InputMessage.Action] = [down, .move(end), up]
    #expect(fixture.peer.inputSent.map(\.action) == (stalled ? [] : drag))
    fixture.peer.acceptInput = true
    controller.displayFrame()
    let expected = drag + [.move(hover)]
    #expect(fixture.peer.inputSent == expected.enumerated().map { InputMessage(UInt64($0.offset + 1), $0.element) })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func focusLossKeepsMovesBeforeRetainedReleases(queuesMouseUp: Bool) async throws {
    let fixture = try await ControllerFixture(keyboard: FakeKeyboardTap())
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.5, y: 0.5)
    let hover = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.hasInputBufferCapacity = false
    fixture.controller.mouse(.move, at: end, in: picture)

    var expected: [InputMessage.Action] = [.down(.left, 1, start), .move(end)]
    if queuesMouseUp {
        fixture.peer.acceptInput = false
        fixture.controller.mouse(.up(.left, 1), at: end, in: picture)
        fixture.controller.mouse(.move, at: hover, in: picture)
        fixture.peer.acceptInput = true
        expected += [.up(.left, 1, end), .move(hover)]
    }
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent.map(\.action) == expected + [.releaseAll])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func focusLossCancelsQueuedKeysWithoutLosingTheirDragPosition(queuesMouseUp: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.acceptInput = false
    fixture.controller.mouse(.move, at: end, in: picture)
    #expect(keyboard.key("Escape"))
    var expected: [InputMessage.Action] = [.down(.left, 1, start), .move(end)]
    if queuesMouseUp {
        fixture.controller.mouse(.up(.left, 1), at: end, in: picture)
        expected.append(.up(.left, 1, end))
    }
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent.map(\.action) == expected + [.releaseAll])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func focusLossPreservesQueuedMouseTransitions(capturesKeyboard: Bool) async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession(capturingKeyboard: capturesKeyboard)

    let point = CGPoint(x: 0.25, y: 0.25)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    fixture.peer.acceptInput = false
    fixture.controller.mouse(.down(.left, 1), at: point, in: picture)
    if capturesKeyboard {
        #expect(keyboard.key("KeyA"))
    }
    fixture.controller.mouse(.up(.left, 1), at: point, in: picture)
    fixture.controller.setSessionWindowFocused(false)

    fixture.peer.acceptInput = true
    #expect(await fixture.peer.waitForInput(.releaseAll) == InputMessage(3, .releaseAll))
    #expect(fixture.peer.inputSent == [
        InputMessage(1, .down(.left, 1, point)),
        InputMessage(2, .up(.left, 1, point)),
        InputMessage(3, .releaseAll),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossPreservesAnIndependentClickAfterCancellingAModifiedClick() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let modified = CGPoint(x: 0.25, y: 0.25)
    let independent = CGPoint(x: 0.75, y: 0.75)
    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    fixture.peer.acceptInput = false
    #expect(keyboard.key("MetaLeft"))
    fixture.controller.mouse(.down(.left, 1), at: modified, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: modified, in: picture)
    #expect(keyboard.key("MetaLeft", down: false))
    fixture.controller.mouse(.down(.left, 1), at: independent, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: independent, in: picture)
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent.map(\.action) == [.down(.left, 1, independent), .up(.left, 1, independent), .releaseAll])
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusLossEndsTheSentDragBeforeAnIndependentClick() async throws {
    let keyboard = FakeKeyboardTap()
    let fixture = try await ControllerFixture(keyboard: keyboard)
    defer { fixture.connection.finish() }
    try await fixture.startFocusedSession()

    let picture = CGRect(x: 0, y: 0, width: 1, height: 1)
    let start = CGPoint(x: 0.25, y: 0.25)
    let end = CGPoint(x: 0.5, y: 0.5)
    let click = CGPoint(x: 0.75, y: 0.75)
    fixture.controller.mouse(.down(.left, 1), at: start, in: picture)
    fixture.peer.acceptInput = false
    #expect(keyboard.key("ShiftLeft"))
    fixture.controller.mouse(.up(.left, 1), at: end, in: picture)
    #expect(keyboard.key("ShiftLeft", down: false))
    fixture.controller.mouse(.down(.left, 1), at: click, in: picture)
    fixture.controller.mouse(.up(.left, 1), at: click, in: picture)
    fixture.peer.acceptInput = true
    fixture.controller.setSessionWindowFocused(false)

    #expect(fixture.peer.inputSent == [
        InputMessage(1, .down(.left, 1, start)), InputMessage(2, .up(.left, 1, end)),
        InputMessage(3, .down(.left, 1, click)), InputMessage(4, .up(.left, 1, click)),
        InputMessage(5, .releaseAll),
    ])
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

@Test(.timeLimit(.minutes(1))) @MainActor func mouseFrameKeepsOnlyTheLatestMoveAndPreservesButtonOrder() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 0, y: 50, width: 200, height: 100)
    let controller = fixture.controller

    controller.mouse(.down(.right, 1), at: CGPoint(x: 100, y: 10), in: picture)
    controller.mouse(.move, at: CGPoint(x: 20, y: 80), in: picture)
    controller.mouse(.move, at: CGPoint(x: 50, y: 75), in: picture)
    #expect(fixture.peer.inputSent.isEmpty)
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

@Test(.timeLimit(.minutes(1))) @MainActor func blackBarReleaseKeepsTheLatestMoveDespiteTheFrameCapacityLimit() async throws {
    let fixture = try await ControllerFixture()
    defer { fixture.connection.finish() }
    try await fixture.startSession()
    let picture = CGRect(x: 40, y: 0, width: 120, height: 120)
    let down = InputMessage(1, .down(.left, 1, CGPoint(x: 0.5, y: 0.5)))
    let lastMove: InputMessage.Action = .move(CGPoint(x: 0.75, y: 0.25))

    fixture.controller.mouse(.down(.left, 1), at: CGPoint(x: 100, y: 60), in: picture)
    fixture.peer.hasInputBufferCapacity = false
    fixture.controller.mouse(.move, at: CGPoint(x: 110, y: 40), in: picture)
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputSent == [down])
    fixture.controller.mouse(.move, at: CGPoint(x: 130, y: 30), in: picture)
    fixture.controller.mouse(.move, at: CGPoint(x: 185, y: 20), in: picture)
    fixture.controller.mouse(.up(.left, 1), at: CGPoint(x: 185, y: 30), in: picture)
    let up: InputMessage.Action = .up(.left, 1, CGPoint(x: 1, y: 0.25))
    let expected = [down, InputMessage(2, lastMove), InputMessage(3, up)]
    #expect(fixture.peer.inputSent == expected)
    fixture.peer.hasInputBufferCapacity = true
    fixture.controller.displayFrame()
    #expect(fixture.peer.inputSent == expected)
}

@MainActor private final class AnswerPeer: SessionPeer {
    var steps: [String] = []
    let closure = AsyncStream.makeStream(of: Void.self)
    private(set) var closed = false
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var hasInputBufferCapacity = true
    var acceptInput = true
    var rejectedAction: InputMessage.Action?
    var rejectOnce: InputMessage.Action?
    private let inputMessages = AsyncStream.makeStream(of: InputMessage.self)
    private(set) var inputSent: [InputMessage] = []

    func sendInput(_ message: InputMessage) -> Bool {
        guard acceptInput, rejectedAction != message.action else { return false }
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
