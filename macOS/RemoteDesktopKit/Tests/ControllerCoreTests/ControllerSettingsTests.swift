import AppKit
import ControllerCore
import Foundation
import Network
import RemoteCore
import Testing
import TestSupport
import WebRTC

@MainActor private func isolatedDefaults() -> UserDefaults { MemoryDefaults() }

@Test @MainActor func controllerPreferencesStartWithTheTicketDefaults() {
    let preferences = ControllerPreferences(defaults: isolatedDefaults())

    #expect(preferences.fullScreenMode == .separateSpace)
    #expect(!preferences.fullScreenHidesDock)
    #expect(!preferences.fullScreenHidesMenuBar)
    #expect(preferences.remembersSessionWindowFrame)
    #expect(preferences.defaultZoom == .fit)
    #expect(preferences.originalSizePan == .atEdges)
    #expect(preferences.receivingFolder == nil)
    #expect(preferences.largeFileConfirmationBytes == 2 * 1024 * 1024 * 1024)
    #expect(preferences.session == ControllerSessionSettings())
    #expect(preferences.session.reconnectsAutomatically)
    #expect(!preferences.session.preventsDisplaySleep)
    #expect(preferences.session.pausesHiddenVideo)
    #expect(preferences.session.sendsSystemShortcuts)
    #expect(preferences.session.keyRemaps.isEmpty)
    #expect(preferences.session.scrollDirection == .followsSystem)
    #expect(preferences.session.scrollSpeed == 1)
    // Matching changes the Mac mini's own display, so it stays off until the owner turns it on.
    #expect(!preferences.session.matchesHostResolutionInFullScreen)
}

@Test @MainActor func controllerPreferencesPersistEachSettingAcrossLaunches() {
    let defaults = isolatedDefaults()
    let remap = KeyRemap(local: KeyChord(.option, "ArrowLeft"), remote: KeyChord(.command, "ArrowLeft"))
    let folder = URL(filePath: "/tmp/接收", directoryHint: .isDirectory)
    var changes = 0
    do {
        let preferences = ControllerPreferences(defaults: defaults)
        preferences.onChange = { changes += 1 }
        preferences.fullScreenMode = .currentSpace
        preferences.fullScreenHidesDock = true
        preferences.fullScreenHidesMenuBar = true
        preferences.remembersSessionWindowFrame = false
        preferences.defaultZoom = .original
        preferences.originalSizePan = .followsPointer
        preferences.receivingFolder = folder
        preferences.largeFileConfirmationBytes = 512 * 1024 * 1024
        preferences.session.reconnectsAutomatically = false
        preferences.session.preventsDisplaySleep = true
        preferences.session.pausesHiddenVideo = false
        preferences.session.sendsSystemShortcuts = false
        preferences.session.keyRemaps = [remap]
        preferences.session.scrollDirection = .reversed
        preferences.session.scrollSpeed = 2.5
        preferences.session.matchesHostResolutionInFullScreen = true
    }
    #expect(changes == 16)

    let relaunched = ControllerPreferences(defaults: defaults)
    #expect(relaunched.fullScreenMode == .currentSpace)
    #expect(relaunched.fullScreenHidesDock)
    #expect(relaunched.fullScreenHidesMenuBar)
    #expect(!relaunched.remembersSessionWindowFrame)
    #expect(relaunched.defaultZoom == .original)
    #expect(relaunched.originalSizePan == .followsPointer)
    #expect(relaunched.receivingFolder == folder)
    #expect(relaunched.largeFileConfirmationBytes == 512 * 1024 * 1024)
    #expect(relaunched.session == ControllerSessionSettings(
        reconnectsAutomatically: false, preventsDisplaySleep: true, pausesHiddenVideo: false,
        sendsSystemShortcuts: false, keyRemaps: [remap], scrollDirection: .reversed, scrollSpeed: 2.5,
        matchesHostResolutionInFullScreen: true
    ))
}

@Test @MainActor func controllerPreferencesIgnoreUnreadableValuesAndClampTheScrollSpeed() {
    let defaults = isolatedDefaults()
    defaults.set("cinema", forKey: ControllerPreferences.Key.fullScreenMode)
    defaults.set(Data("not json".utf8), forKey: ControllerPreferences.Key.keyRemaps)
    defaults.set(40.0, forKey: ControllerPreferences.Key.scrollSpeed)
    defaults.set(-1, forKey: ControllerPreferences.Key.largeFileConfirmationBytes)

    let preferences = ControllerPreferences(defaults: defaults)
    #expect(preferences.fullScreenMode == .separateSpace)
    #expect(preferences.session.keyRemaps.isEmpty)
    #expect(preferences.session.scrollSpeed == ControllerSessionSettings.scrollSpeedRange.upperBound)
    #expect(preferences.largeFileConfirmationBytes == 2 * 1024 * 1024 * 1024)

    preferences.session.scrollSpeed = 0
    #expect(preferences.session.scrollSpeed == ControllerSessionSettings.scrollSpeedRange.lowerBound)
}

// MARK: - Session engine fixtures

@MainActor private final class SettingsConnection: SignalingConnection {
    private let incoming = AsyncStream.makeStream(of: (SignalingMessage, CheckedContinuation<Void, any Error>).self)
    private let registered = AsyncStream.makeStream(of: Void.self)
    private(set) var sent: [SignalingMessage] = []

    func send(_ message: SignalingMessage) async throws { sent.append(message) }
    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async { finish() }
    func abort() { finish() }

    func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        try await register()
        registered.continuation.yield()
        for await (message, completion) in incoming.stream {
            do {
                try await receive(message)
                completion.resume()
            } catch {
                completion.resume(throwing: error)
                throw error
            }
        }
    }

    func waitForRegistration() async {
        var registrations = registered.stream.makeAsyncIterator()
        _ = await registrations.next()
    }

    func deliver(_ message: SignalingMessage) async throws {
        try await withCheckedThrowingContinuation { completion in
            if case .terminated = incoming.continuation.yield((message, completion)) {
                completion.resume(throwing: CancellationError())
            }
        }
    }

    func finish() { incoming.continuation.finish() }
}

@MainActor private final class SettingsPeer: ControllerSessionPeer {
    var onCursor: ((CursorShape) -> Void)?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    private var pathMonitor = ICEPathMonitor()
    var onPathChange: PeerPathHandler? {
        get { pathMonitor.onPathChange }
        set { pathMonitor.onPathChange = newValue }
    }
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    var isPointerChannelOpen = false
    var hasInputBufferCapacity = true
    let transferChannel: (any TransferChannel)? = nil
    var acceptsVideoRequests = true
    private(set) var inputSent: [InputMessage.Action] = []
    private(set) var videoRequests: [SessionVideoRequest] = []
    private(set) var closed = false

    func sendPointer(_ message: InputMessage) -> Bool { false }
    func sendInput(_ message: InputMessage) -> Bool {
        inputSent.append(message.action)
        return true
    }
    func sendSessionVideo(_ request: SessionVideoRequest) -> Bool {
        guard acceptsVideoRequests else { return false }
        videoRequests.append(request)
        return true
    }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func makeAnswer() async throws -> String { "answer" }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func readStatistics() async -> PeerStatistics { PeerStatistics() }
    func close() {
        pathMonitor.close()
        closed = true
    }

    func failPath() async {
        await pathMonitor.report(.failed)
    }

    var keys: [InputMessage.Action] {
        inputSent.filter {
            switch $0 {
            case .keyDown, .keyUp: true
            default: false
            }
        }
    }

    var scrolls: [ScrollInput] {
        inputSent.compactMap {
            guard case let .scroll(scroll, _) = $0 else { return nil }
            return scroll
        }
    }

    func clearInput() { inputSent.removeAll() }
}

@MainActor private final class SettingsKeyboard: KeyboardEventTap {
    private var receive: (@MainActor (ControllerKeyEvent) -> Bool)?

    func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor (KeyboardEventTapInterruption) -> Void
    ) -> Bool {
        receive = receiving
        return true
    }

    func stop() { receive = nil }

    /// Returns whether the engine consumed the key instead of passing it to macOS.
    @discardableResult func press(_ key: PhysicalKey, down: Bool = true, repeatKey: Bool = false) -> Bool {
        receive?(ControllerKeyEvent(key: key, isDown: down, isRepeat: repeatKey)) ?? false
    }
}

@MainActor private struct SettingsAccess: ControllerPermissionAccess {
    let accessibilityGranted = true
    func requestAuthorization() {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
    func openSettings(_ url: URL) {}
}

@MainActor private final class RecordingDisplaySleep: DisplaySleepPrevention {
    private(set) var events: [String] = []
    var isHeld: Bool { events.last == "hold" }

    func hold() { events.append("hold") }
    func release() { events.append("release") }
}

@MainActor private struct SettingsSession {
    let connection = SettingsConnection()
    let peer = SettingsPeer()
    let keyboard = SettingsKeyboard()
    let displaySleep = RecordingDisplaySleep()
    let controller: ControllerSessionEngine
    let host = Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true)

    init(
        settings: ControllerSessionSettings = ControllerSessionSettings(),
        videoPriority: SessionVideoPriority = .quality,
        saveVideoPriority: @escaping (SessionVideoPriority) -> Void = { _ in },
        saveKeyboardCapture: @escaping (Bool) -> Void = { _ in },
        clock: ReconnectClock? = nil, account: AccountSignIn? = nil
    ) async throws {
        controller = ControllerSessionEngine(
            name: "MacBook", installationID: "install-1", makePeer: { [peer] _, _ in peer },
            access: SettingsAccess(), makeConnection: { [connection] _ in connection }, account: account,
            keyboard: keyboard,
            saveKeyboardCapturePreference: saveKeyboardCapture,
            now: { clock?.now ?? .now },
            sleepUntil: { deadline in
                if let clock { try await clock.sleep(until: deadline) }
                else { try await ContinuousClock().sleep(until: deadline) }
            },
            sessionSettings: settings, displaySleep: displaySleep,
            videoPriority: videoPriority, saveVideoPriority: saveVideoPriority
        )
        controller.connect(to: "server")
        await connection.waitForRegistration()
        try await connection.deliver(SignalingMessage(.deviceList([host])))
    }

    func start(openInput: Bool = true) async throws {
        try #require(await controller.requestSession(with: host))
        try await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
        guard openInput else { return }
        controller.setSessionWindowFocused(true)
        controller.setSessionPictureReady(true)
        peer.onInput?(.opened)
    }

    func finish() { connection.finish() }
}

// MARK: - Keyboard

@Test(.timeLimit(.minutes(1))) @MainActor func keyRemapReplacesTheLocalChordUntilItsRowIsDisabled() async throws {
    let remap = KeyRemap(local: KeyChord(.option, "ArrowLeft"), remote: KeyChord(.command, "ArrowLeft"))
    let session = try await SettingsSession(settings: ControllerSessionSettings(keyRemaps: [remap]))
    defer { session.finish() }
    try await session.start()
    let keyboard = session.keyboard
    let peer = session.peer

    #expect(keyboard.press("AltLeft"))
    #expect(keyboard.press("ArrowLeft"))
    #expect(keyboard.press("ArrowLeft", repeatKey: true))
    #expect(keyboard.press("ArrowLeft", down: false))
    #expect(keyboard.press("AltLeft", down: false))
    #expect(peer.keys == [
        .keyDown("AltLeft"),
        .keyUp("AltLeft"), .keyDown("MetaLeft"), .keyDown("ArrowLeft"),
        .keyDown("ArrowLeft", repeatKey: true),
        .keyUp("ArrowLeft"), .keyUp("MetaLeft"), .keyDown("AltLeft"),
        .keyUp("AltLeft"),
    ])

    peer.clearInput()
    var disabled = remap
    disabled.isEnabled = false
    session.controller.sessionSettings.keyRemaps = [disabled]
    keyboard.press("AltLeft")
    keyboard.press("ArrowLeft")
    keyboard.press("ArrowLeft", down: false)
    keyboard.press("AltLeft", down: false)
    #expect(peer.keys == [.keyDown("AltLeft"), .keyDown("ArrowLeft"), .keyUp("ArrowLeft"), .keyUp("AltLeft")])
}

/// Rows that share a local chord: the first enabled one applies, as before the table (DKS-546).
@Test(.timeLimit(.minutes(1))) @MainActor func keyRemapRowsWithTheSameLocalChordApplyTheFirstEnabledOne() async throws {
    let first = KeyRemap(local: KeyChord(.option, "KeyA"), remote: KeyChord(.command, "KeyA"))
    let second = KeyRemap(local: KeyChord(.option, "KeyA"), remote: KeyChord(.control, "KeyB"))
    let session = try await SettingsSession(settings: ControllerSessionSettings(keyRemaps: [first, second]))
    defer { session.finish() }
    try await session.start()
    let keyboard = session.keyboard

    keyboard.press("AltLeft")
    keyboard.press("KeyA")
    keyboard.press("KeyA", down: false)
    keyboard.press("AltLeft", down: false)
    #expect(session.peer.keys.filter { if case .keyDown = $0 { true } else { false } }
        == [.keyDown("AltLeft"), .keyDown("MetaLeft"), .keyDown("KeyA"), .keyDown("AltLeft")])

    session.peer.clearInput()
    var disabled = first
    disabled.isEnabled = false
    session.controller.sessionSettings.keyRemaps = [disabled, second]
    keyboard.press("AltLeft")
    keyboard.press("KeyA")
    keyboard.press("KeyA", down: false)
    keyboard.press("AltLeft", down: false)
    #expect(session.peer.keys.filter { if case .keyDown = $0 { true } else { false } }
        == [.keyDown("AltLeft"), .keyDown("ControlLeft"), .keyDown("KeyB"), .keyDown("AltLeft")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func keyRemapDoesNotRepressAModifierReleasedFirst() async throws {
    let remap = KeyRemap(local: KeyChord(.command, "KeyQ"), remote: KeyChord([.control, .shift], "KeyQ"))
    let session = try await SettingsSession(settings: ControllerSessionSettings(keyRemaps: [remap]))
    defer { session.finish() }
    try await session.start()
    let keyboard = session.keyboard

    keyboard.press("MetaLeft")
    keyboard.press("KeyQ")
    keyboard.press("MetaLeft", down: false)
    keyboard.press("KeyQ", down: false)
    // Without modifiers the row does not match.
    keyboard.press("KeyQ")
    keyboard.press("KeyQ", down: false)
    #expect(session.peer.keys == [
        .keyDown("MetaLeft"),
        .keyUp("MetaLeft"), .keyDown("ControlLeft"), .keyDown("ShiftLeft"), .keyDown("KeyQ"),
        .keyUp("KeyQ"), .keyUp("ShiftLeft"), .keyUp("ControlLeft"),
        .keyDown("KeyQ"), .keyUp("KeyQ"),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func systemShortcutsReachTheHostOnlyWhenTheSettingAllowsIt(sendsSystemShortcuts: Bool) async throws {
    let session = try await SettingsSession(settings: ControllerSessionSettings(sendsSystemShortcuts: sendsSystemShortcuts))
    defer { session.finish() }
    try await session.start()
    let keyboard = session.keyboard

    #expect(keyboard.press("MetaLeft"))
    #expect(keyboard.press("Tab") == sendsSystemShortcuts)
    #expect(keyboard.press("Tab", down: false) == sendsSystemShortcuts)
    // Other ⌘ chords still reach the host.
    #expect(keyboard.press("KeyC"))
    #expect(keyboard.press("KeyC", down: false))
    #expect(keyboard.press("MetaLeft", down: false))
    let tab: [InputMessage.Action] = sendsSystemShortcuts ? [.keyDown("Tab"), .keyUp("Tab")] : []
    #expect(session.peer.keys == [.keyDown("MetaLeft")] + tab + [.keyDown("KeyC"), .keyUp("KeyC"), .keyUp("MetaLeft")])
}

@Test(.timeLimit(.minutes(1))) @MainActor func automaticKeyboardCaptureSettingIsSavedAndStopsForwarding() async throws {
    var saved: [Bool] = []
    let session = try await SettingsSession(saveKeyboardCapture: { saved.append($0) })
    defer { session.finish() }
    try await session.start()
    #expect(session.controller.automaticKeyboardCapture)
    #expect(session.keyboard.press("KeyA"))

    session.controller.setAutomaticKeyboardCapture(false)
    #expect(!session.controller.automaticKeyboardCapture)
    #expect(!session.controller.keyboardCaptureActive)
    #expect(!session.keyboard.press("KeyB"))
    session.controller.setAutomaticKeyboardCapture(false)
    #expect(saved == [false])
}

// MARK: - Scrolling

@Test(.timeLimit(.minutes(1)), arguments: [
    (SessionScrollDirection.followsSystem, 1.0, 3.0, -6.0),
    (.reversed, 1.0, -3.0, 6.0),
    (.followsSystem, 2.5, 7.5, -15.0),
    (.reversed, 0.5, -1.5, 3.0),
])
@MainActor func scrollSettingsAdjustTheDeltasSentToTheHost(
    direction: SessionScrollDirection, speed: Double, expectedX: Double, expectedY: Double
) async throws {
    let session = try await SettingsSession(
        settings: ControllerSessionSettings(scrollDirection: direction, scrollSpeed: speed)
    )
    defer { session.finish() }
    try await session.start()
    let picture = CGRect(x: 0, y: 0, width: 200, height: 100)

    session.controller.mouse(.scroll(ScrollInput(deltaX: 3, deltaY: -6, scrollPhase: 2)), at: CGPoint(x: 50, y: 50),
                             in: picture)
    #expect(session.peer.scrolls == [ScrollInput(deltaX: expectedX, deltaY: expectedY, scrollPhase: 2)])
}

// MARK: - Reconnecting and power

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func automaticReconnectSettingDecidesWhatAFailedPeerDoes(reconnects: Bool) async throws {
    let session = try await SettingsSession(settings: ControllerSessionSettings(reconnectsAutomatically: reconnects))
    defer { session.finish() }
    try await session.start()
    #expect(session.controller.state.active)

    await session.peer.failPath()
    if reconnects {
        #expect(session.controller.state == .reconnecting)
        #expect(session.controller.reconnectStartedAt != nil)
    } else {
        #expect(session.controller.state == .disconnected(.networkInterrupted))
        #expect(session.controller.reconnectStartedAt == nil)
    }
    #expect(session.peer.closed)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func automaticReconnectSettingDecidesWhatALongICEDisconnectionDoes(reconnects: Bool) async throws {
    let clock = ReconnectClock()
    let session = try await SettingsSession(
        settings: ControllerSessionSettings(reconnectsAutomatically: reconnects), clock: clock
    )
    defer { session.finish() }
    try await session.start()
    let connectivityChanged = try #require(session.peer.onICEConnectivityChange)

    connectivityChanged(.disconnected)
    #expect(session.controller.isNetworkUnstable)
    clock.advance(to: 11)
    try await waitUntil { !session.controller.state.active || session.controller.state == .reconnecting }
    if reconnects {
        #expect(session.controller.state == .reconnecting)
    } else {
        #expect(session.controller.state == .disconnected(.networkInterrupted))
        #expect(session.controller.reconnectStartedAt == nil)
    }
    #expect(session.peer.closed)
    #expect(!session.controller.isNetworkUnstable)
}

@Test(.timeLimit(.minutes(1))) @MainActor func preventingDisplaySleepHoldsAnAssertionOnlyDuringTheSession() async throws {
    let session = try await SettingsSession(settings: ControllerSessionSettings(preventsDisplaySleep: true))
    defer { session.finish() }
    let displaySleep = session.displaySleep
    #expect(displaySleep.events.isEmpty)

    try await session.start()
    #expect(displaySleep.events == ["hold"])

    // Turning the setting off mid-session releases immediately; turning it on holds again.
    session.controller.sessionSettings.preventsDisplaySleep = false
    #expect(displaySleep.events == ["hold", "release"])
    session.controller.sessionSettings.preventsDisplaySleep = true
    #expect(displaySleep.isHeld)

    await session.controller.disconnect()
    #expect(!session.controller.state.active)
    #expect(displaySleep.events == ["hold", "release", "hold", "release"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func displaySleepIsNotHeldWhenTheSettingIsOff() async throws {
    let session = try await SettingsSession()
    defer { session.finish() }
    try await session.start()
    await session.controller.disconnect()
    #expect(session.displaySleep.events.isEmpty)
}

// MARK: - Picture priority and hidden windows

@Test(.timeLimit(.minutes(1))) @MainActor func pictureRequestDefaultsToQualityAndSwitchesWithoutANewPeer() async throws {
    var saved: [SessionVideoPriority] = []
    let session = try await SettingsSession(saveVideoPriority: { saved.append($0) })
    defer { session.finish() }
    try await session.start(openInput: false)
    #expect(session.peer.videoRequests.isEmpty)

    session.peer.onInput?(.opened)
    #expect(session.controller.videoPriority == .quality)
    #expect(session.peer.videoRequests == [SessionVideoRequest(priority: .quality, paused: false)])

    session.controller.setVideoPriority(.smoothness)
    session.controller.setVideoPriority(.smoothness)
    #expect(saved == [.smoothness])
    #expect(session.peer.videoRequests.last == SessionVideoRequest(priority: .smoothness, paused: false))
    #expect(session.peer.videoRequests.count == 2)
    #expect(!session.peer.closed)
    #expect(session.connection.sent.filter { $0.kind == .sessionRequest }.count == 1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hiddenSessionWindowPausesThePictureAndResumesWhenShown() async throws {
    let session = try await SettingsSession(videoPriority: .smoothness)
    defer { session.finish() }
    try await session.start()
    let controller = session.controller
    let peer = session.peer
    #expect(!controller.isVideoPaused)

    controller.setSessionWindowVisible(false)
    try await waitUntil { controller.isVideoPaused }
    #expect(peer.videoRequests.last == SessionVideoRequest(priority: .smoothness, paused: true))

    // Showing the window resumes at once, so the host restarts encoding with a key frame.
    controller.setSessionWindowVisible(true)
    #expect(!controller.isVideoPaused)
    #expect(peer.videoRequests == [
        SessionVideoRequest(priority: .smoothness, paused: false),
        SessionVideoRequest(priority: .smoothness, paused: true),
        SessionVideoRequest(priority: .smoothness, paused: false),
    ])

    // With the setting off a hidden window keeps the picture running.
    controller.sessionSettings.pausesHiddenVideo = false
    controller.setSessionWindowVisible(false)
    try await Task.sleep(for: .milliseconds(700))
    #expect(!controller.isVideoPaused)
    #expect(peer.videoRequests.count == 3)
    controller.sessionSettings.pausesHiddenVideo = true
    #expect(controller.isVideoPaused)
    #expect(peer.videoRequests.last == SessionVideoRequest(priority: .smoothness, paused: true))
}

@Test(.timeLimit(.minutes(1))) @MainActor func brieflyHiddenSessionWindowKeepsThePictureRunning() async throws {
    let session = try await SettingsSession()
    defer { session.finish() }
    try await session.start()
    let controller = session.controller

    // A Space switch or Mission Control covers the window for a moment.
    controller.setSessionWindowVisible(false)
    controller.setSessionWindowVisible(true)
    try await Task.sleep(for: .milliseconds(700))
    #expect(!controller.isVideoPaused)
    #expect(session.peer.videoRequests == [SessionVideoRequest(priority: .quality, paused: false)])

    // Closing a hidden window leaves the next window's picture running.
    controller.setSessionWindowVisible(false)
    controller.sessionWindowClosed()
    try await Task.sleep(for: .milliseconds(700))
    #expect(!controller.isVideoPaused)
}

@MainActor private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
        try #require(ContinuousClock.now < deadline, "Timed out waiting for the condition")
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func pictureRequestRetriesUntilTheInputChannelAcceptsIt() async throws {
    let session = try await SettingsSession()
    defer { session.finish() }
    session.peer.acceptsVideoRequests = false
    try await session.start()
    #expect(session.peer.videoRequests.isEmpty)

    session.peer.acceptsVideoRequests = true
    let deadline = ContinuousClock.now + .seconds(5)
    while session.peer.videoRequests.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(session.peer.videoRequests == [SessionVideoRequest(priority: .quality, paused: false)])
}

// MARK: - Matching the host's resolution in full screen

private let fullScreenPicture = ControllerScreen(width: 1512, height: 950, scale: 2)

@Test(.timeLimit(.minutes(1))) @MainActor func fullScreenAsksTheHostToMatchOnlyWithTheSettingOn() async throws {
    let session = try await SettingsSession()
    defer { session.finish() }
    try await session.start()
    let controller = session.controller
    let peer = session.peer

    // Off by default: full screen keeps the host's own mode.
    controller.setFullScreenPicture(fullScreenPicture)
    #expect(peer.videoRequests == [SessionVideoRequest(priority: .quality, paused: false)])

    controller.sessionSettings.matchesHostResolutionInFullScreen = true
    #expect(peer.videoRequests.last == SessionVideoRequest(priority: .quality, paused: false,
                                                           matchScreen: fullScreenPicture))
    // Other picture changes keep asking for the match.
    controller.setVideoPriority(.smoothness)
    #expect(peer.videoRequests.last == SessionVideoRequest(priority: .smoothness, paused: false,
                                                           matchScreen: fullScreenPicture))

    controller.setFullScreenPicture(nil)
    #expect(peer.videoRequests.last == SessionVideoRequest(priority: .smoothness, paused: false))

    controller.setFullScreenPicture(fullScreenPicture)
    controller.sessionSettings.matchesHostResolutionInFullScreen = false
    #expect(peer.videoRequests.suffix(2) == [
        SessionVideoRequest(priority: .smoothness, paused: false, matchScreen: fullScreenPicture),
        SessionVideoRequest(priority: .smoothness, paused: false),
    ])
    #expect(peer.videoRequests.count == 6)
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionStartedInFullScreenAsksForTheMatchWhenInputOpens() async throws {
    let session = try await SettingsSession(settings: ControllerSessionSettings(matchesHostResolutionInFullScreen: true))
    defer { session.finish() }
    session.controller.setFullScreenPicture(fullScreenPicture)
    try await session.start()

    #expect(session.peer.videoRequests == [
        SessionVideoRequest(priority: .quality, paused: false, matchScreen: fullScreenPicture),
    ])
}

@Test(.timeLimit(.minutes(1))) @MainActor func closingAFullScreenWindowForgetsItsScreenForTheNextSession() async throws {
    let session = try await SettingsSession(settings: ControllerSessionSettings(matchesHostResolutionInFullScreen: true))
    defer { session.finish() }
    // A window closed in full screen does not always report leaving it.
    session.controller.setFullScreenPicture(fullScreenPicture)
    session.controller.sessionWindowClosed()
    try await session.start()

    #expect(session.peer.videoRequests == [SessionVideoRequest(priority: .quality, paused: false)])
}

@Test(.timeLimit(.minutes(1))) @MainActor func statisticsShowWhyTheHostKeptItsResolution() async throws {
    let session = try await SettingsSession()
    defer { session.finish() }
    try await session.start()
    func matchField(after frame: String) async throws -> String? {
        let sample = try JSONDecoder().decode(HostVideoDiagnostics.self, from: Data(frame.utf8))
        session.peer.onInput?(.hostVideoDiagnostics(sample))
        let statistics = try #require(await session.controller.sampleStatistics())
        return statistics.connectionFields(inputEchoRTT: nil).first { $0.label == "主机分辨率匹配" }?.value
    }

    #expect(try await matchField(
        after: #"{"type":"hostVideoDiagnostics","idleFrames":0,"displayMatch":{"result":"noSuitableMode"}}"#
    ) == "共享显示器没有宽高比相差 3% 以内的模式，保持原分辨率")
    // Outside full screen, or before the host reports a match, the row stays out of the overlay.
    #expect(try await matchField(after: #"{"type":"hostVideoDiagnostics","idleFrames":0}"#) == nil)
}

// MARK: - Original-size panning

private let panViewport = CGSize(width: 400, height: 300)
private let panPicture = CGSize(width: 1000, height: 900)

@Test func edgePanningIgnoresMovesInsideThePictureAndPansAtTheEdges() {
    func pan(_ pointer: CGPoint, _ movement: CGVector, from origin: CGPoint) -> CGPoint {
        SessionPan.origin(for: .atEdges, pointer: pointer, movement: movement, current: origin,
                          viewport: panViewport, content: panPicture)
    }
    let start = CGPoint(x: 300, y: 200)
    #expect(pan(CGPoint(x: 200, y: 150), CGVector(dx: 30, dy: -20), from: start) == start)
    // Moving away from an edge while still inside its band does not pan either.
    #expect(pan(CGPoint(x: 390, y: 150), CGVector(dx: -5, dy: 0), from: start) == start)
    #expect(pan(CGPoint(x: 390, y: 150), CGVector(dx: 12, dy: 0), from: start) == CGPoint(x: 312, y: 200))
    #expect(pan(CGPoint(x: 4, y: 150), CGVector(dx: -12, dy: 0), from: start) == CGPoint(x: 288, y: 200))
    #expect(pan(CGPoint(x: 200, y: 2), CGVector(dx: 0, dy: -50), from: start) == CGPoint(x: 300, y: 150))
    #expect(pan(CGPoint(x: 200, y: 299), CGVector(dx: 0, dy: 50), from: start) == CGPoint(x: 300, y: 250))
    // The picture never scrolls past its own edges.
    #expect(pan(CGPoint(x: 399, y: 299), CGVector(dx: 500, dy: 500), from: start) == CGPoint(x: 600, y: 600))
    #expect(pan(CGPoint(x: 0, y: 0), CGVector(dx: -500, dy: -500), from: start) == .zero)
}

@Test func followingPanningKeepsThePictureUnderThePointer() {
    func pan(_ pointer: CGPoint, from origin: CGPoint = CGPoint(x: 37, y: 11)) -> CGPoint {
        SessionPan.origin(for: .followsPointer, pointer: pointer, movement: CGVector(dx: 1, dy: 1), current: origin,
                          viewport: panViewport, content: panPicture)
    }
    #expect(pan(CGPoint(x: 0, y: 0)) == .zero)
    #expect(pan(CGPoint(x: 200, y: 150)) == CGPoint(x: 300, y: 300))
    #expect(pan(CGPoint(x: 100, y: 75)) == CGPoint(x: 150, y: 150))
    #expect(pan(CGPoint(x: 400, y: 300)) == CGPoint(x: 600, y: 600))
    #expect(pan(CGPoint(x: 900, y: -40)) == CGPoint(x: 600, y: 0))
}

// MARK: - Session window

@MainActor private final class KeySettingsWindow: SessionWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor private func settingsWindow(
    _ preferences: ControllerPreferences, defaults: UserDefaults, key: Bool = false
) -> SessionWindow {
    _ = NSApplication.shared
    let controller = ControllerSessionEngine(name: "MacBook", installationID: "window-test", makePeer: { _, _ in
        throw CancellationError()
    }, keyboard: SettingsKeyboard(), displaySleep: RecordingDisplaySleep())
    let frame = CGRect(x: 0, y: 0, width: 480, height: 270)
    return key ? KeySettingsWindow(contentRect: frame, controller: controller, defaults: defaults, preferences: preferences)
        : SessionWindow(contentRect: frame, controller: controller, defaults: defaults, preferences: preferences)
}

@Test(arguments: [(false, false), (true, false), (false, true), (true, true)])
@MainActor func fullScreenHidesTheDockAndMenuBarOnlyWhenAsked(hidesDock: Bool, hidesMenuBar: Bool) {
    let defaults = isolatedDefaults()
    let preferences = ControllerPreferences(defaults: defaults)
    preferences.fullScreenHidesDock = hidesDock
    preferences.fullScreenHidesMenuBar = hidesMenuBar
    let window = settingsWindow(preferences, defaults: defaults)
    defer { window.close() }

    let options = window.window(window, willUseFullScreenPresentationOptions: [.autoHideToolbar, .hideDock])
    #expect(options.contains(.fullScreen))
    #expect(!options.contains(.autoHideToolbar))
    #expect(options.contains(.hideDock) == (hidesDock || hidesMenuBar))
    #expect(options.contains(.autoHideDock) == !(hidesDock || hidesMenuBar))
    #expect(options.contains(.hideMenuBar) == hidesMenuBar)
    #expect(options.contains(.autoHideMenuBar) == !hidesMenuBar)
}

// Fills the screen and hides the Dock for real, so it runs only when asked for.
@Test(.enabled(if: WindowTests.enabled, "会在屏幕上打开窗口，默认不跑；要跑请设 MAC_DESKTOP_WINDOW_TESTS=1"),
      .enabled(if: NSScreen.main != nil, "Filling the screen needs a display"))
@MainActor func currentSpaceFullScreenCoversTheScreenAndRestoresTheWindow() throws {
    let defaults = isolatedDefaults()
    let preferences = ControllerPreferences(defaults: defaults)
    preferences.fullScreenMode = .currentSpace
    preferences.fullScreenHidesDock = true
    let window = settingsWindow(preferences, defaults: defaults, key: true)
    defer { window.close() }
    window.center()
    window.orderFront(nil)
    let screen = try #require(window.screen)
    let original = window.frame
    let originalOptions = NSApp.presentationOptions

    // The separate AppKit test app clicks the green button into this mode: a click
    // here leaves AppKit work behind that ends the Swift Testing process.
    window.perform(.fullScreen)
    #expect(window.fillsCurrentSpace)
    #expect(!window.styleMask.contains(.fullScreen))
    #expect(window.frame == screen.frame)
    // The filled screen shows only the picture: the title bar comes back when it ends.
    #expect(window.contentView?.frame.size == screen.frame.size)
    #expect(window.titleVisibility == .hidden)
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        #expect(window.standardWindowButton(button)?.isHidden == true)
    }
    #expect(window.presentation.isFullScreen)
    #expect(window.presentation.effectiveZoom == .fit)
    #expect(NSApp.presentationOptions == [.hideDock, .autoHideMenuBar])

    // Switching to another window gives the Dock and menu bar back until the session window is key again.
    window.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
    #expect(NSApp.presentationOptions == originalOptions)
    window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
    #expect(NSApp.presentationOptions == [.hideDock, .autoHideMenuBar])

    window.perform(.fullScreen)
    #expect(!window.fillsCurrentSpace)
    #expect(window.frame == original)
    #expect(window.titleVisibility == .visible)
    #expect(!window.styleMask.contains(.fullSizeContentView))
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        #expect(window.standardWindowButton(button)?.isHidden == false)
    }
    #expect(!window.presentation.isFullScreen)
    #expect(NSApp.presentationOptions == originalOptions)

    // Closing a filled window gives the Dock and menu bar back too.
    window.perform(.fullScreen)
    window.close()
    #expect(!window.fillsCurrentSpace)
    #expect(window.frame == original)
    #expect(NSApp.presentationOptions == originalOptions)
}

@Test @MainActor func sessionWindowRestoresItsFrameOnlyWhenTheSettingRemembersIt() {
    let defaults = isolatedDefaults()
    let preferences = ControllerPreferences(defaults: defaults)
    let name = "ControllerSettingsTests-\(UUID().uuidString)"
    defer { NSWindow.removeFrame(usingName: name) }
    let saved = CGRect(x: 40, y: 60, width: 640, height: 360)
    do {
        let window = settingsWindow(preferences, defaults: defaults)
        window.applyFramePreference(autosaveName: name)
        window.setFrame(saved, display: false)
        window.saveFrame(usingName: name)
        // A closed window can outlive the test scope; give its autosave name back.
        window.setFrameAutosaveName("")
        window.close()
    }

    let remembering = settingsWindow(preferences, defaults: defaults)
    remembering.applyFramePreference(autosaveName: name)
    #expect(remembering.frame.size == saved.size)
    remembering.setFrameAutosaveName("")
    remembering.close()

    preferences.remembersSessionWindowFrame = false
    let forgetting = settingsWindow(preferences, defaults: defaults)
    forgetting.applyFramePreference(autosaveName: name)
    #expect(forgetting.contentLayoutRect.size == CGSize(width: 480, height: 270))
    forgetting.close()

    // Remembering again starts from the default instead of a frame saved before the setting was off.
    preferences.remembersSessionWindowFrame = true
    let again = settingsWindow(preferences, defaults: defaults)
    again.applyFramePreference(autosaveName: name)
    #expect(again.contentLayoutRect.size == CGSize(width: 480, height: 270))
    again.close()
}

// Fills the screen for real, so it runs only when asked for.
@Test(.enabled(if: WindowTests.enabled, "会在屏幕上打开窗口，默认不跑；要跑请设 MAC_DESKTOP_WINDOW_TESTS=1"),
      .enabled(if: NSScreen.main != nil, "Filling the screen needs a display"))
@MainActor func currentSpaceFullScreenKeepsTheRememberedFrameOfTheWindow() throws {
    let defaults = isolatedDefaults()
    let preferences = ControllerPreferences(defaults: defaults)
    preferences.fullScreenMode = .currentSpace
    let name = "ControllerSettingsTests-\(UUID().uuidString)"
    defer { NSWindow.removeFrame(usingName: name) }
    /// The size a session window opens at on the next launch.
    func nextLaunchSize() -> CGSize {
        let next = settingsWindow(preferences, defaults: defaults)
        defer { next.setFrameAutosaveName(""); next.close() }
        next.applyFramePreference(autosaveName: name)
        return next.frame.size
    }

    let window = settingsWindow(preferences, defaults: defaults, key: true)
    defer { window.setFrameAutosaveName(""); window.close() }
    window.applyFramePreference(autosaveName: name)
    window.orderFront(nil)
    let screen = try #require(window.screen)
    window.setFrame(CGRect(x: screen.frame.minX + 40, y: screen.frame.minY + 60, width: 640, height: 360), display: false)
    let original = window.frame

    // Leaving the filled screen keeps remembering later moves and resizes.
    window.perform(.fullScreen)
    #expect(window.frame == screen.frame)
    window.perform(.fullScreen)
    #expect(window.frame == original)
    #expect(window.frameAutosaveName == name)
    window.setFrame(CGRect(origin: original.origin, size: CGSize(width: 600, height: 340)), display: false)
    let resized = window.frame

    // Quitting or crashing while the screen is filled leaves the frame from before filling.
    window.perform(.fullScreen)
    #expect(window.frame == screen.frame)
    window.setFrameAutosaveName("")
    #expect(nextLaunchSize() == resized.size)
}

@Test @MainActor func sessionPictureStartsAndResetsAtTheDefaultZoom() {
    let defaults = isolatedDefaults()
    let preferences = ControllerPreferences(defaults: defaults)
    preferences.defaultZoom = .original
    let presentation = SessionPresentation(defaults: defaults, preferences: preferences)
    #expect(presentation.zoom == .original)

    presentation.zoom = .fit
    presentation.showsStatistics = true
    presentation.resetForNextSession()
    #expect(presentation.zoom == .original)
    #expect(!presentation.showsStatistics)

    preferences.defaultZoom = .fit
    presentation.zoom = .original
    presentation.resetForNextSession()
    #expect(presentation.zoom == .fit)
}

@Test(.timeLimit(.minutes(1))) @MainActor func fullScreenWindowReportsThePictureAreaBelowItsTopInset() async throws {
    let defaults = isolatedDefaults()
    let preferences = ControllerPreferences(defaults: defaults)
    preferences.fullScreenMode = .currentSpace
    let session = try await SettingsSession(settings: ControllerSessionSettings(matchesHostResolutionInFullScreen: true))
    defer { session.finish() }
    try await session.start()
    _ = NSApplication.shared
    let window = SessionWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 270), controller: session.controller,
                               defaults: defaults, preferences: preferences)
    defer { window.close() }
    // The window is never put on screen (DKS-526): filling the screen only sets its frame.
    let screen = try #require(window.screen)

    window.perform(.fullScreen)
    let inset = try #require(window.presentation.fullScreenTopInset)
    #expect(session.peer.videoRequests.last?.matchScreen == ControllerScreen(
        width: screen.frame.width, height: screen.frame.height - inset, scale: screen.backingScaleFactor
    ))

    window.perform(.fullScreen)
    #expect(session.peer.videoRequests.last == SessionVideoRequest(priority: .quality, paused: false))
}

@Test func settingsWindowHasTheFivePanesInOrder() {
    #expect(ControllerSettingsPane.allCases.map(\.title) == ["通用", "键盘与鼠标", "画面", "文件与剪贴板", "账号与 Go 服务"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func exportedControllerDiagnosticsDescribeTheCurrentOperationalSettings() async throws {
    let preferences = ControllerPreferences(defaults: isolatedDefaults())
    let storage = ControllerCredentialStorage()
    let email = "diagnostics-private@example.com"
    try #require(storage.save(StoredDeviceCredential(
        credential: "diagnostics-private-credential", accountID: "diagnostics-private-account",
        email: email, serverAddress: "server"
    )))
    let account = AccountSignIn(
        device: AccountDevice(role: .controller, installationID: "install-1", name: "MacBook"),
        serverAddress: "server", storage: storage
    )
    let session = try await SettingsSession(account: account)
    defer { session.finish() }
    let controller = session.controller

    let defaults = try await exportedControllerAppDetails(controller, preferences: preferences)
    #expect(defaults.contains("\n系统快捷键：发给主机\n"))
    #expect(defaults.contains("\n已启用的按键映射：0\n"))
    #expect(defaults.contains("\n滚动方向：跟随本机设置\n"))
    #expect(defaults.contains("\n滚动速度：1.0×\n"))
    #expect(defaults.contains("\n全屏时让主机分辨率匹配本机屏幕：关\n"))
    #expect(defaults.contains("\n画面优先：画质优先\n"))
    #expect(defaults.contains("\nGo 服务连接状态：已连接\n"))
    #expect(!defaults.contains("diagnostics-private"))

    controller.sessionSettings = ControllerSessionSettings(
        sendsSystemShortcuts: false,
        keyRemaps: [
            KeyRemap(local: KeyChord(.option, "ArrowLeft"), remote: KeyChord(.command, "ArrowRight")),
            KeyRemap(isEnabled: false, local: KeyChord(.option, "ArrowUp"), remote: KeyChord(.command, "ArrowDown")),
        ],
        scrollDirection: .reversed, scrollSpeed: 2.5, matchesHostResolutionInFullScreen: true
    )
    controller.setVideoPriority(.smoothness)
    await controller.signOut()
    let changed = try await exportedControllerAppDetails(controller, preferences: preferences)
    #expect(changed.contains("\n系统快捷键：留在本机\n"))
    #expect(changed.contains("\n已启用的按键映射：1\n"))
    #expect(changed.contains("\n滚动方向：反向\n"))
    #expect(changed.contains("\n滚动速度：2.5×\n"))
    #expect(changed.contains("\n全屏时让主机分辨率匹配本机屏幕：开\n"))
    #expect(changed.contains("\n画面优先：流畅优先\n"))
    #expect(changed.contains("\nGo 服务连接状态：已退出登录\n"))
    #expect(!changed.contains("Arrow"))
}

@Test(arguments: [SessionPanMode.followsPointer, .atEdges])
func panningLeavesAPictureThatFitsTheWindowInPlace(mode: SessionPanMode) {
    let origin = SessionPan.origin(for: mode, pointer: CGPoint(x: 399, y: 1), movement: CGVector(dx: 9, dy: -9),
                                   current: .zero, viewport: panViewport, content: CGSize(width: 300, height: 200))
    #expect(origin == .zero)
}

/// DKS-595: `ForceTURNRelay` is a test switch outside the settings window. Off unless set; set with `defaults write`,
/// the next session's ICE uses only the TURN relay, and the diagnostics export records its value either way. DKS-601:
/// the export takes it with the controller's other lines about itself as `appStatus`, as 「导出诊断信息…」 does.
@Test @MainActor func forceTURNRelayLimitsTheNextSessionToTheRelayAndIsInTheDiagnostics() async throws {
    let defaults = MemoryDefaults()
    let preferences = ControllerPreferences(defaults: defaults)
    // The controller makes its peers this way (ControllerApp).
    let factory = WebRTCSessionFactory(relayOnly: { preferences.forcesTURNRelay })
    let controller = ControllerSessionEngine(name: "MacBook", installationID: "diagnostics-test", makePeer: { _, _ in
        throw CancellationError()
    }, keyboard: SettingsKeyboard(), displaySleep: RecordingDisplaySleep())

    #expect(ControllerPreferences.Key.forceTURNRelay == "ForceTURNRelay")
    #expect(!preferences.forcesTURNRelay)
    let everyPath = try factory.makePeer(iceServers: [], codec: .h264)
    defer { everyPath.close() }
    #expect(WebRTCSessionFactory.iceTransportPolicy(of: everyPath) == .all)
    let off = try await exportedControllerAppDetails(controller, preferences: preferences)
    #expect(off.contains("\nForceTURNRelay：关\n"))
    // The permission lines come first, then the test switches.
    let accessibility = "\n辅助功能：\(controller.accessibilityStatus.label)\n"
    #expect(off.contains(accessibility + "键盘捕获：会话中可用\nForceTURNRelay：关\n"))

    defaults.set(true, forKey: "ForceTURNRelay")
    #expect(preferences.forcesTURNRelay)
    let relayed = try factory.makePeer(iceServers: [], codec: .h264)
    defer { relayed.close() }
    #expect(WebRTCSessionFactory.iceTransportPolicy(of: relayed) == .relay)
    #expect(try await exportedControllerAppDetails(controller, preferences: preferences)
        .contains("\nForceTURNRelay：开（ICE 只走 TURN 中继）\n"))
}

@MainActor private func exportedControllerAppDetails(
    _ controller: ControllerSessionEngine, preferences: ControllerPreferences
) async throws -> String {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }

    let exporter = DiagnosticExporter(role: .controller,
                                      debugLog: RollingDebugLog(directory: directory.appending(path: "debug"))) {
        _, _ in .system([])
    }
    var result: Result<URL, any Error>?
    exporter.startExport(to: directory, version: "1.0", build: "1", sessionStatistics: nil,
                         appStatus: controller.diagnosticAppStatus(preferences: preferences),
                         serverAddress: "localhost") { result = $0 }
    await exporter.finishPendingWork()
    let archive = try #require(result).get()
    defer { try? FileManager.default.removeItem(at: archive) }
    let unzip = Process()
    let output = Pipe()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unzip.arguments = ["-p", archive.path, "app.txt"]
    unzip.standardOutput = output
    try unzip.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    unzip.waitUntilExit()
    try #require(unzip.terminationStatus == 0)
    return String(decoding: data, as: UTF8.self)
}
