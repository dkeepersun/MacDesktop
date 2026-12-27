import CoreGraphics
import CoreVideo
import Foundation
import HostCore
import RemoteCore
import Testing

// MARK: - Fakes

private func mode(_ id: Int32, _ width: Int, _ height: Int, scale: Int = 1, hz: Double = 60) -> DisplayMode {
    DisplayMode(id: id, width: width, height: height, pixelWidth: width * scale, pixelHeight: height * scale,
                refreshRate: hz)
}

private let native = mode(1, 1920, 1080)
private let wide1680 = mode(2, 1680, 1050)
private let retina1440 = mode(3, 1440, 900, scale: 2)
private let small1280 = mode(4, 1280, 800)
private let tinyRetina840 = mode(5, 840, 525, scale: 2)
private let threeByTwo = mode(6, 1512, 1008)
private let fourByThree = mode(7, 1600, 1200)
private let retina1080 = mode(8, 1920, 1080, scale: 2)
private let macBook = ControllerScreen(width: 1512, height: 950, scale: 2)

/// The shared display as CoreGraphics and ScreenCaptureKit see it. Switching a mode changes what capture reports.
@MainActor private final class FakeDisplay: DisplayModeControl {
    let id: CGDirectDisplayID
    var modes: [DisplayMode]
    var current: DisplayMode? {
        didSet { capture?.mainDisplay = configuration }
    }
    var secondaryDisplay: FakeDisplay?
    var acceptsSwitches = true
    private(set) var switches: [DisplayMode] = []
    weak var capture: MatchCapture?

    init(modes: [DisplayMode] = [native, wide1680, retina1440, small1280, tinyRetina840, threeByTwo, fourByThree],
         current: DisplayMode = native, id: CGDirectDisplayID = 1) {
        self.id = id
        self.modes = modes
        self.current = current
    }

    var configuration: SharedDisplayConfiguration? {
        current.map { mode in
            SharedDisplayConfiguration(id: id, logicalSize: CGSize(width: mode.width, height: mode.height),
                                       pixelSize: CGSize(width: mode.pixelWidth, height: mode.pixelHeight))
        }
    }

    func currentMode(of display: CGDirectDisplayID) -> DisplayMode? {
        display == id ? current : secondaryDisplay?.currentMode(of: display)
    }

    func modes(of display: CGDirectDisplayID) -> [DisplayMode] {
        display == id ? modes : secondaryDisplay?.modes(of: display) ?? []
    }

    func setMode(_ mode: DisplayMode, of display: CGDirectDisplayID) -> Bool {
        if display != id { return secondaryDisplay?.setMode(mode, of: display) ?? false }
        guard acceptsSwitches, current != nil, modes.contains(mode) else { return false }
        switches.append(mode)
        current = mode
        return true
    }
}

@MainActor private final class MatchCapture: DisplayCapture {
    private weak var sharedDisplay: FakeDisplay?
    var mainDisplay: SharedDisplayConfiguration?
    private(set) var displayBounds: CGRect?
    /// Each start delivers a frame, so the host's first-frame check never restarts capture by itself.
    private(set) var frameCounts = CaptureFrameCounts()
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    /// Runs inside each stop, while the stream being replaced still counts as the current one.
    var whileStopping: (@MainActor () -> Void)?
    /// The stream size of every capture start, as the ScreenCaptureKit adapter would configure it.
    private(set) var startedSizes: [CGSize] = []
    private(set) var startedDisplayIDs: [CGDirectDisplayID] = []
    private(set) var stops = 0
    private(set) var capturing = false
    /// Holds a capture start until the test lets it finish.
    var beforeStarting: (@MainActor () async -> Void)?
    var failsToStart = false

    init(display: FakeDisplay) {
        share(display)
    }

    func share(_ display: FakeDisplay) {
        sharedDisplay?.capture = nil
        sharedDisplay = display
        mainDisplay = display.configuration
        display.capture = self
    }

    func checkScreenRecording() async throws {}
    func start(
        displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws {
        guard let display = mainDisplay, display.id == displayID,
              let size = configuration.captureSize(for: display.pixelSize) else {
            throw DisplayCaptureError.mainDisplayUnavailable
        }
        await beforeStarting?()
        if failsToStart { throw DisplayCaptureError.mainDisplayUnavailable }
        startedSizes.append(size)
        startedDisplayIDs.append(displayID)
        displayBounds = CGRect(origin: CGPoint(x: 0, y: 0), size: display.logicalSize)
        capturing = true
        frameCounts.delivered += 1
    }
    func stop() async {
        stops += 1
        whileStopping?()
        capturing = false
    }
    func refreshStaticFrame() {}

    /// macOS posts its screen-parameters notification after the switch has finished.
    func reportConfigurationChange() { onDisplayConfigurationChange?() }
}

@MainActor private final class MatchPeer: HostSessionPeer {
    var onPathChange: PeerPathHandler?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    let localCandidates = AsyncStream<ICECandidate> { $0.finish() }
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    let hasInputBufferCapacity = true
    let transferChannel: (any TransferChannel)? = nil
    private(set) var diagnostics: [HostVideoDiagnostics] = []
    private(set) var closed = false

    /// The echoes and not-executed results the host sent back.
    private(set) var results: [InputMessage] = []

    func sendInput(_ message: InputMessage) -> Bool {
        results.append(message)
        return true
    }
    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink {
        MatchSink()
    }
    func createDataChannel(label: String) throws {}
    func makeOffer() async throws -> String { "offer" }
    func sendCursor(_ shape: CursorShape) async -> Bool { true }
    func sendVideoDiagnostics(_ sample: HostVideoDiagnostics) -> Bool {
        diagnostics.append(sample)
        return true
    }
    private(set) var captureStatuses: [HostCaptureStatus] = []
    func sendCaptureStatus(_ status: HostCaptureStatus) -> Bool {
        captureStatuses.append(status)
        return true
    }
    func closeWithFinalStatistics() -> Task<PeerStatistics?, Never> {
        close()
        return Task { nil }
    }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func makeAnswer() async throws -> String { "" }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func readStatistics() async -> PeerStatistics { PeerStatistics() }
    func close() { closed = true }

    func request(_ screen: ControllerScreen?) {
        onInput?(.sessionVideo(SessionVideoRequest(priority: .quality, paused: false, matchScreen: screen)))
    }
}

private final class MatchSink: SharedDisplayVideoSink {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions) -> Bool {
        true
    }
}

@MainActor private struct MatchAccess: HostPermissionAccess {
    let screenRecordingGranted = true
    let accessibilityGranted = true
    func requestAuthorization(_ permission: PrivacySettings) {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
    func openSettings(_ url: URL) {}
}

@MainActor private final class MatchScreenLock: HostScreenLock {
    var isLocked = false {
        didSet { onChange?() }
    }
    var onChange: (@MainActor () -> Void)?
}

private func temporaryRecordURL() -> URL {
    URL.temporaryDirectory.appending(path: "DisplayModeTests-\(UUID().uuidString)").appending(path: "restore.json")
}

@MainActor private func eventually(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
        try #require(ContinuousClock.now < deadline, "Timed out waiting for the condition")
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// A host with one session whose input channel is open.
@MainActor private final class MatchHost {
    let display: FakeDisplay
    let capture: MatchCapture
    let peer = MatchPeer()
    let recordURL: URL
    var sent: [SignalingMessage] = []
    var clicks: [PostedMouseEvent] = []
    private(set) var engine: HostSessionEngine!

    /// `settle` stands in for the wait after a display switch before mouse presses go through again.
    init(
        display: FakeDisplay = FakeDisplay(), recordURL: URL = temporaryRecordURL(), screenLock: MatchScreenLock? = nil,
        settle: @escaping @MainActor (Duration) async throws -> Void = { _ in }
    ) async throws {
        self.display = display
        self.recordURL = recordURL
        capture = MatchCapture(display: display)
        engine = HostSessionEngine(
            capture: capture, access: MatchAccess(),
            displayModes: SessionDisplayModes(control: display, recordURL: recordURL),
            screenLock: screenLock, sleepWhileDisplaySwitches: settle,
            inject: { [unowned self] event in
                clicks.append(event)
                return true
            },
            makePeer: { [peer] _, _ in peer }, send: { [unowned self] in sent.append($0) }
        )
        try await engine.receive(SignalingMessage(.sessionStarted(sessionID: "session", iceServers: [])))
        await peer.onPathChange?(.direct)
        peer.onInput?(.opened)
    }

    /// Waits until the capture restarted after a switch and mouse presses go through again.
    func waitForCapture(starts: Int) async throws {
        try await eventually { capture.startedSizes.count == starts && capture.capturing && !engine.isSwitchingDisplay }
    }
}

// MARK: - CoreGraphics adapter (read only: tests never switch this Mac's display)

@Test @MainActor func coreGraphicsListsTheCurrentModeAsOneItCanSwitchBackTo() throws {
    let control = CoreGraphicsDisplayModes()
    // A runner without an online display has nothing to read.
    guard let current = control.currentMode(of: CGMainDisplayID()) else { return }
    #expect(control.modes(of: CGMainDisplayID()).contains(current))
    #expect(current.width > 0 && current.height > 0 && current.pixelWidth >= current.width)
}

// MARK: - Choosing a mode

@Test(arguments: [
    // The 3:2 mode has the controller's width, but the 16:10 ones fit its full screen.
    ([native, wide1680, retina1440, small1280, tinyRetina840, threeByTwo], retina1440 as DisplayMode?),
    // A HiDPI mode far smaller than the controller's screen would blow the host's interface up.
    ([native, wide1680, small1280, tinyRetina840], wide1680),
    ([native, tinyRetina840], tinyRetina840),
    // Within 3 %, the closest shape wins over the closest size.
    ([native, mode(9, 1600, 1000), mode(10, 1512, 970)], mode(9, 1600, 1000)),
    ([native, mode(11, 1680, 1050, hz: 30), mode(12, 1680, 1050, hz: 60)], mode(12, 1680, 1050, hz: 60)),
])
@MainActor func hostSwitchesToTheModeShapedMostLikeTheControllersFullScreen(
    modes: [DisplayMode], expected: DisplayMode?
) async throws {
    let host = try await MatchHost(display: FakeDisplay(modes: modes))
    host.peer.request(macBook)

    #expect(host.display.switches == [expected].compactMap { $0 })
    let chosen = try #require(expected)
    #expect(host.engine.displayMatch == HostDisplayMatch(.switched, width: chosen.width, height: chosen.height,
                                                         hiDPI: chosen.isHiDPI))
    await host.engine.close()
}

@Test(arguments: [
    // 4:3 and 16:9 are both more than 3 % off 1512×950.
    ([native, fourByThree, retina1080], native, HostDisplayMatch(.noSuitableMode)),
    ([native, wide1680], wide1680, HostDisplayMatch(.alreadyMatching)),
] as [([DisplayMode], DisplayMode, HostDisplayMatch)])
@MainActor func hostKeepsItsModeWhenNoneFitsBetterAndSaysWhy(
    modes: [DisplayMode], current: DisplayMode, reason: HostDisplayMatch
) async throws {
    let host = try await MatchHost(display: FakeDisplay(modes: modes, current: current))
    host.peer.request(macBook)

    #expect(host.display.switches.isEmpty)
    #expect(host.display.current == current)
    #expect(host.engine.displayMatch == reason)
    #expect(host.capture.startedSizes.count == 1)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func unusableScreenFromTheControllerRestoresInsteadOfSwitching() async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)

    host.peer.request(ControllerScreen(width: 1512, height: .nan, scale: 2))
    try await host.waitForCapture(starts: 3)
    #expect(host.display.current == native)
    #expect(host.engine.displayMatch == nil)
    // Repeating the request while nothing changed leaves the display alone.
    host.peer.request(nil)
    #expect(host.display.switches == [retina1440, native])
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionEndingWhileCaptureRestartsLeavesTheDisplayRestoredAndCaptureStopped()
    async throws {
    let host = try await MatchHost()
    let (gate, opener) = AsyncStream.makeStream(of: Void.self)
    host.capture.beforeStarting = {
        var iterator = gate.makeAsyncIterator()
        _ = await iterator.next()
    }
    // Full screen on and off within one moment, then the controller disconnects mid-restart.
    host.peer.request(macBook)
    host.peer.request(nil)
    host.peer.request(macBook)
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "session", reason: .peerEnded)))
    let closing = Task { await host.engine.close() }
    for _ in 0..<4 { opener.yield() }
    await closing.value

    #expect(host.display.current == native)
    #expect(host.display.switches == [retina1440, native, retina1440, native])
    #expect(!host.capture.capturing)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
}

@Test(.timeLimit(.minutes(1))) @MainActor func captureThatCannotRestartAfterTheSwitchEndsTheSessionAndRestores() async throws {
    let host = try await MatchHost()
    host.capture.failsToStart = true
    host.peer.request(macBook)

    try await eventually { !host.engine.state.active }
    await host.engine.close()
    #expect(host.engine.state == .disconnected(.networkInterrupted))
    #expect(host.sent.last == SignalingMessage(.sessionEnded(sessionID: "session", reason: .networkInterrupted)))
    #expect(host.display.current == native)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
}

// MARK: - Switching during the session

@Test(.timeLimit(.minutes(1))) @MainActor func sessionSwitchKeepsTheSessionAndStreamsTheNewModeWithMatchingClicks() async throws {
    let host = try await MatchHost()
    #expect(host.capture.startedSizes == [CGSize(width: 1920, height: 1080)])

    host.peer.request(macBook)
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 2)
    host.capture.reportConfigurationChange()

    // 2880×1800 pixels, scaled into the 1920×1080 stream ceiling without changing shape.
    #expect(host.capture.startedSizes.last == CGSize(width: 1728, height: 1080))
    #expect(host.capture.stops == 1)
    #expect(host.engine.state == .direct)
    #expect(!host.peer.closed)
    #expect(!host.sent.contains { $0.kind == .sessionEnded })

    // The controller's corners land on the corners of the new 1440×900 desktop.
    host.peer.onInput?(.message(InputMessage(1, .down(.left, 1, CGPoint(x: 1, y: 1)))))
    host.peer.onInput?(.message(InputMessage(2, .up(.left, 1, CGPoint(x: 0, y: 0)))))
    try await eventually { host.clicks.count == 2 }
    #expect(host.clicks.map(\.point) == [CGPoint(x: 1439, y: 899), CGPoint(x: 0, y: 0)])
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func clicksWhileTheSessionsOwnSwitchRestartsCaptureAreRefused() async throws {
    let (settled, settle) = AsyncStream.makeStream(of: Void.self)
    let host = try await MatchHost(settle: { _ in
        var iterator = settled.makeAsyncIterator()
        _ = await iterator.next()
    })
    host.peer.request(macBook)
    try await eventually { host.capture.startedSizes.count == 2 && host.capture.capturing }

    let corner = CGPoint(x: 1, y: 1)
    host.peer.onInput?(.message(InputMessage(1, .down(.left, 1, corner))))
    host.peer.onInput?(.message(InputMessage(2, .up(.left, 1, corner))))
    try await eventually { host.peer.results.count == 2 }
    #expect(host.peer.results == [InputMessage(1, .notExecuted), InputMessage(2, .notExecuted)])
    #expect(host.clicks.isEmpty)
    // The controller asked for this switch, so it is not told about a change on the Mac mini.
    #expect(host.peer.captureStatuses.isEmpty)

    settle.yield()
    try await eventually { !host.engine.isSwitchingDisplay }
    host.peer.onInput?(.message(InputMessage(3, .down(.left, 1, corner))))
    try await eventually { host.clicks.count == 1 }
    #expect(host.clicks.map(\.point) == [CGPoint(x: 1439, y: 899)])
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func switchWhileTheMacMiniIsLockedCapturesTheNewModeOnceUnlocked() async throws {
    let lock = MatchScreenLock()
    let host = try await MatchHost(screenLock: lock)
    lock.isLocked = true
    try await eventually { !host.capture.capturing }
    #expect(host.engine.captureInterruption == .screenLocked)

    host.peer.request(macBook)
    host.capture.reportConfigurationChange()
    #expect(host.display.current == retina1440)
    try await Task.sleep(for: .milliseconds(100))
    #expect(host.capture.startedSizes.count == 1, "Capture stays paused while the Mac mini is locked")
    #expect(!host.capture.capturing)
    #expect(host.engine.state == .direct)

    lock.isLocked = false
    try await host.waitForCapture(starts: 2)
    #expect(host.capture.startedSizes.last == CGSize(width: 1728, height: 1080))
    #expect(host.engine.captureInterruption == nil)
    #expect(host.engine.state == .direct)
    await host.engine.close()
    #expect(host.display.current == native)
}

private struct StreamGone: Error {}

@Test(.timeLimit(.minutes(1))) @MainActor func oldStreamFailingDuringTheSessionsOwnRestartShowsNoReasonAndKeepsTheSession()
    async throws {
    let host = try await MatchHost()
    let stopped = try #require(host.capture.onCaptureStopped)
    // macOS reports the stream being replaced as stopped, as it can when the display mode changes.
    host.capture.whileStopping = { stopped(StreamGone()) }

    host.peer.request(macBook)
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 2)
    host.capture.whileStopping = nil
    #expect(host.engine.captureInterruption == nil)
    #expect(host.peer.captureStatuses.isEmpty)
    #expect(host.engine.state == .direct)
    #expect(!host.sent.contains { $0.kind == .sessionEnded })

    // A stream that stops after the session ended changes nothing either.
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "session", reason: .peerEnded)))
    stopped(StreamGone())
    #expect(host.engine.captureInterruption == nil)
    #expect(host.peer.captureStatuses.isEmpty)
    #expect(host.engine.state == .disconnected(.peerEnded))
    await host.engine.close()
    #expect(host.display.current == native)
}

@Test(.timeLimit(.minutes(1))) @MainActor func modeChangedOnTheMacMiniAfterTheSessionsSwitchKeepsTheSessionAndThatMode()
    async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)

    // Someone at the Mac mini picks another mode while the session runs (DKS-272).
    host.display.current = small1280
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 3)
    #expect(host.capture.startedSizes.last == CGSize(width: 1280, height: 800))
    #expect(host.engine.state == .direct)
    #expect(host.engine.displayMatch == HostDisplayMatch(.changedOnHost))
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == nil)

    // Leaving full screen afterwards leaves the Mac mini's own choice alone.
    host.peer.request(nil)
    #expect(host.display.current == small1280)
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == nil)
    await host.engine.close()
    #expect(!host.sent.contains { $0.kind == .sessionEnded })
    #expect(host.display.current == small1280)
    #expect(host.display.switches == [retina1440])
    #expect(host.capture.startedSizes.count == 3)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
}

@Test(.timeLimit(.minutes(1))) @MainActor func displayReportingTheSessionsModeSlightlyDifferentlyIsNotAChangeOnTheMacMini()
    async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)

    // After the session's own switch, macOS reports the desktop a point off from the mode it switched to.
    host.capture.mainDisplay = SharedDisplayConfiguration(
        id: 1, logicalSize: CGSize(width: 1440, height: 899), pixelSize: CGSize(width: 2880, height: 1798)
    )
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 3)

    #expect(host.engine.state == .direct)
    #expect(host.engine.displayMatch == HostDisplayMatch(.switched, width: 1440, height: 900, hiDPI: true))
    #expect(host.peer.captureStatuses.isEmpty)
    await host.engine.close()
    #expect(host.display.current == native)
}

@Test(.timeLimit(.minutes(1))) @MainActor func restartFailingBecauseTheModeChangedOnTheMacMiniFollowsThatMode() async throws {
    let host = try await MatchHost()
    host.capture.beforeStarting = { [unowned host] in
        // The owner changes the mode while capture restarts for the session's switch, so that restart fails,
        // before AppKit reports the change.
        host.display.current = small1280
        host.capture.failsToStart = true
        host.capture.beforeStarting = { host.capture.failsToStart = false }
    }
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)

    #expect(host.capture.startedSizes.last == CGSize(width: 1280, height: 800))
    #expect(host.engine.state == .direct)
    #expect(!host.sent.contains { $0.kind == .sessionEnded })
    await host.engine.close()
    #expect(host.display.current == small1280)
}

@Test(.timeLimit(.minutes(1))) @MainActor func modeChangedOnTheMacMiniWhileTheSessionsSwitchRestartsCaptureWins() async throws {
    let host = try await MatchHost()
    let (gate, opener) = AsyncStream.makeStream(of: Void.self)
    host.capture.beforeStarting = {
        var iterator = gate.makeAsyncIterator()
        _ = await iterator.next()
    }
    host.peer.request(macBook)
    #expect(host.display.current == retina1440)
    // The owner picks another mode before capture has restarted for the session's switch.
    host.display.current = small1280
    host.capture.reportConfigurationChange()
    opener.yield()
    opener.yield()
    try await host.waitForCapture(starts: 3)

    #expect(host.capture.startedSizes.last == CGSize(width: 1280, height: 800))
    #expect(host.engine.state == .direct)
    await host.engine.close()
    #expect(host.display.current == small1280)
    #expect(host.display.switches == [retina1440])
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
}

// MARK: - Display changed on the Mac mini (DKS-272)

private let qhd = mode(13, 2560, 1440)

@Test(.timeLimit(.minutes(1)), arguments: [
    // 2560×1440 pixels scale into the 1920×1080 stream ceiling.
    (qhd, CGSize(width: 1920, height: 1080)),
    (fourByThree, CGSize(width: 1440, height: 1080)),
    (retina1440, CGSize(width: 1728, height: 1080)),
])
@MainActor func resolutionChangedOnTheMacMiniKeepsTheSessionAndStreamsTheNewSize(
    changed: DisplayMode, streamed: CGSize
) async throws {
    let host = try await MatchHost(display: FakeDisplay(modes: [native, qhd, fourByThree, retina1440]))
    #expect(host.capture.startedSizes == [CGSize(width: 1920, height: 1080)])

    host.display.current = changed
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 2)

    #expect(host.capture.startedSizes.last == streamed)
    #expect(host.capture.stops == 1)
    #expect(host.engine.state == .direct)
    #expect(!host.peer.closed)
    #expect(!host.sent.contains { $0.kind == .sessionEnded })
    await host.engine.close()
    // The new mode was chosen on the Mac mini, so it stays.
    #expect(host.display.current == changed)
    #expect(host.display.switches.isEmpty)
}

private let otherDisplay = SharedDisplayConfiguration(
    id: 2, logicalSize: CGSize(width: 1280, height: 720), pixelSize: CGSize(width: 2560, height: 1440)
)

@Test(.timeLimit(.minutes(1))) @MainActor func sharedDisplayUnpluggedWithAnotherDisplaySwitchesToItAndSaysSo() async throws {
    let host = try await MatchHost()

    // macOS makes the remaining display the main one.
    host.display.current = nil
    host.capture.mainDisplay = otherDisplay
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 2)

    #expect(host.capture.startedDisplayIDs == [1, 2])
    #expect(host.capture.startedSizes.last == CGSize(width: 1920, height: 1080))
    #expect(host.engine.state == .direct)
    #expect(!host.sent.contains { $0.kind == .sessionEnded })
    #expect(host.engine.captureInterruption == nil)
    #expect(host.peer.captureStatuses.first == HostCaptureStatus(interruption: nil, displayChange: .display))
    #expect(host.peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func sessionEndingDuringADisplayChangeLeavesTheNextSessionsClicksAlone() async throws {
    let host = try await MatchHost(display: FakeDisplay(modes: [native, qhd]), settle: { _ in
        try await Task.sleep(for: .seconds(60))
    })
    host.display.current = qhd
    host.capture.reportConfigurationChange()
    try await eventually { host.capture.startedSizes.count == 2 }
    #expect(host.engine.isSwitchingDisplay)
    #expect(host.peer.captureStatuses == [HostCaptureStatus(interruption: nil, displayChange: .resolution)])

    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "session", reason: .peerEnded)))
    #expect(!host.engine.isSwitchingDisplay)
    try await host.engine.receive(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    await host.peer.onPathChange?(.direct)
    host.peer.onInput?(.opened)
    // The next session's controller is not told about the last session's change.
    #expect(host.peer.captureStatuses.count == 1)
    host.peer.onInput?(.message(InputMessage(1, .down(.left, 1, CGPoint(x: 1, y: 1)))))
    try await eventually { host.clicks.count == 1 }
    #expect(host.clicks.map(\.point) == [CGPoint(x: 2559, y: 1439)])
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func changesInQuickSuccessionEndAtTheLastResolution() async throws {
    let host = try await MatchHost(display: FakeDisplay(modes: [native, qhd, fourByThree]))
    let (gate, opener) = AsyncStream.makeStream(of: Void.self)
    host.capture.beforeStarting = {
        var iterator = gate.makeAsyncIterator()
        _ = await iterator.next()
    }
    host.display.current = fourByThree
    host.capture.reportConfigurationChange()
    host.display.current = qhd
    host.capture.reportConfigurationChange()
    host.capture.reportConfigurationChange()
    opener.yield()
    opener.yield()
    try await host.waitForCapture(starts: 3)

    #expect(host.capture.startedSizes.last == CGSize(width: 1920, height: 1080))
    #expect(host.capture.displayBounds?.size == CGSize(width: 2560, height: 1440))
    #expect(host.engine.state == .direct)
    #expect(host.peer.captureStatuses == [
        HostCaptureStatus(interruption: nil, displayChange: .resolution), HostCaptureStatus(interruption: nil),
    ])
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func resolutionChangedWhileTheMacMiniIsLockedIsCapturedOnceUnlocked() async throws {
    let lock = MatchScreenLock()
    let host = try await MatchHost(display: FakeDisplay(modes: [native, fourByThree]), screenLock: lock)
    lock.isLocked = true
    try await eventually { !host.capture.capturing }

    host.display.current = fourByThree
    host.capture.reportConfigurationChange()
    try await Task.sleep(for: .milliseconds(100))
    #expect(host.capture.startedSizes.count == 1, "Capture stays paused while the Mac mini is locked")
    #expect(host.engine.captureInterruption == .screenLocked)
    #expect(host.engine.state == .direct)

    lock.isLocked = false
    try await host.waitForCapture(starts: 2)
    #expect(host.capture.startedSizes.last == CGSize(width: 1440, height: 1080))
    #expect(host.engine.captureInterruption == nil)
    #expect(host.peer.captureStatuses.last == HostCaptureStatus(interruption: nil))
    await host.engine.close()
}

/// Holds every capture start at a gate and says when one has reached it.
@MainActor private final class StartGate {
    private let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
    private let (gate, opener) = AsyncStream.makeStream(of: Void.self)

    func hold(_ capture: MatchCapture) {
        capture.beforeStarting = { [arrived, gate] in
            arrived.yield()
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
        }
    }

    func waitForStart() async {
        var iterator = arrivals.makeAsyncIterator()
        _ = await iterator.next()
    }

    func open(_ starts: Int) {
        for _ in 0..<starts { opener.yield() }
    }
}

/// Records how many capture starts there were each time the host waits before letting presses through again.
@MainActor private final class SettleLog {
    var startsAtSettle: [Int] = []
    weak var capture: MatchCapture?
}

@Test(.timeLimit(.minutes(1))) @MainActor func displayChangingAgainWhileItsReturnResumesCaptureStreamsTheLatestMode()
    async throws {
    let log = SettleLog()
    let host = try await MatchHost(display: FakeDisplay(modes: [native, qhd, fourByThree]), settle: { [log] _ in
        log.startsAtSettle.append(log.capture?.startedSizes.count ?? -1)
    })
    log.capture = host.capture
    host.display.current = nil
    host.capture.reportConfigurationChange()
    try await eventually { host.engine.captureInterruption == .displayDisconnected && !host.capture.capturing }

    // macOS often brings a display back in one mode and switches it to another a moment later.
    let gate = StartGate()
    gate.hold(host.capture)
    host.display.current = fourByThree
    host.capture.reportConfigurationChange()
    await gate.waitForStart()
    host.display.current = qhd
    host.capture.reportConfigurationChange()
    gate.open(2)
    try await eventually {
        host.capture.capturing && !host.engine.isSwitchingDisplay && host.engine.captureInterruption == nil
    }

    #expect(host.capture.startedSizes.last == CGSize(width: 1920, height: 1080))
    #expect(host.capture.displayBounds?.size == CGSize(width: 2560, height: 1440))
    // Presses wait from the start of the capture that runs at the latest mode.
    #expect(log.startsAtSettle == [host.capture.startedSizes.count])
    host.peer.onInput?(.message(InputMessage(1, .down(.left, 1, CGPoint(x: 1, y: 1)))))
    try await eventually { host.clicks.count == 1 }
    #expect(host.clicks.map(\.point) == [CGPoint(x: 2559, y: 1439)])
    #expect(host.engine.state == .direct)
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func resolutionChangedWhileCaptureResumesAfterUnlockingStreamsTheNewSize()
    async throws {
    let lock = MatchScreenLock()
    let host = try await MatchHost(display: FakeDisplay(modes: [native, fourByThree]), screenLock: lock)
    lock.isLocked = true
    try await eventually { !host.capture.capturing }

    let gate = StartGate()
    gate.hold(host.capture)
    lock.isLocked = false
    await gate.waitForStart()
    host.display.current = fourByThree
    host.capture.reportConfigurationChange()
    gate.open(2)
    try await eventually {
        host.capture.capturing && !host.engine.isSwitchingDisplay && host.engine.captureInterruption == nil
    }

    #expect(host.capture.startedSizes.last == CGSize(width: 1440, height: 1080))
    #expect(host.capture.displayBounds?.size == CGSize(width: 1600, height: 1200))
    host.peer.onInput?(.message(InputMessage(1, .down(.left, 1, CGPoint(x: 1, y: 1)))))
    try await eventually { host.clicks.count == 1 }
    #expect(host.clicks.map(\.point) == [CGPoint(x: 1599, y: 1199)])
    #expect(host.engine.state == .direct)
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func clicksDuringADisplayChangeAreRefusedUntilTheNewPictureSettles() async throws {
    let (settled, settle) = AsyncStream.makeStream(of: Void.self)
    let host = try await MatchHost(display: FakeDisplay(modes: [native, qhd]), settle: { _ in
        var iterator = settled.makeAsyncIterator()
        _ = await iterator.next()
    })
    let center = CGPoint(x: 0.5, y: 0.5)
    host.peer.onInput?(.message(InputMessage(1, .down(.left, 1, center))))
    try await eventually { host.clicks.count == 1 }

    host.display.current = qhd
    host.capture.reportConfigurationChange()
    // The button held across the change is released where it was pressed, as at the end of a session.
    #expect(host.clicks.last == PostedMouseEvent(kind: .up(.left), point: CGPoint(x: 960, y: 540), clickCount: 1))
    try await eventually { host.capture.startedSizes.count == 2 && host.capture.capturing }

    // The controller may still show the old picture: its clicks are not executed.
    let corner = CGPoint(x: 1, y: 1)
    host.peer.onInput?(.message(InputMessage(2, .up(.left, 1, center))))
    host.peer.onInput?(.message(InputMessage(3, .down(.left, 1, corner))))
    host.peer.onInput?(.message(InputMessage(4, .up(.left, 1, corner))))
    try await eventually { host.peer.results.count == 4 }
    #expect(host.peer.results == [
        InputMessage(1, .echo), InputMessage(2, .notExecuted), InputMessage(3, .notExecuted),
        InputMessage(4, .notExecuted),
    ])
    #expect(host.clicks.count == 2)
    #expect(host.engine.isSwitchingDisplay)

    settle.yield()
    try await eventually { !host.engine.isSwitchingDisplay }
    host.peer.onInput?(.message(InputMessage(5, .down(.left, 1, corner))))
    host.peer.onInput?(.message(InputMessage(6, .up(.left, 1, .zero))))
    try await eventually { host.clicks.count == 4 }
    #expect(host.clicks.suffix(2).map(\.point) == [CGPoint(x: 2559, y: 1439), CGPoint(x: 0, y: 0)])
    await host.engine.close()
}

// MARK: - Restoring the original mode

@Test(.timeLimit(.minutes(1))) @MainActor func leavingFullScreenRestoresTheModeAndKeepsStreaming() async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == "已为远程会话调整分辨率")

    host.peer.request(nil)
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 3)

    #expect(host.display.current == native)
    #expect(host.capture.startedSizes.last == CGSize(width: 1920, height: 1080))
    #expect(host.engine.state == .direct)
    #expect(host.engine.displayMatch == nil)
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == nil)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))

    // Entering full screen again switches again.
    host.peer.request(macBook)
    #expect(host.display.switches == [retina1440, native, retina1440])
    await host.engine.close()
    #expect(host.display.current == native)
}

enum DisplayModeSessionEnd: String, CaseIterable, Sendable {
    case controllerEnded, controllerEndedOverInput, networkInterrupted, inputChannelClosed, hostQuit
}

@Test(.timeLimit(.minutes(1)), arguments: DisplayModeSessionEnd.allCases)
@MainActor func everyWayASessionEndsRestoresTheOriginalMode(end: DisplayModeSessionEnd) async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)
    #expect(host.display.current == retina1440)
    #expect(FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))

    switch end {
    case .controllerEnded:
        try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "session", reason: .peerEnded)))
    case .networkInterrupted:
        await host.peer.onPathChange?(.failed)
    case .controllerEndedOverInput:
        // DKS-470: the controller's notice over the peer, without signaling.
        host.peer.onInput?(.sessionEnded(nil))
        #expect(host.display.current == native)
    case .inputChannelClosed:
        host.peer.onInput?(.closed)
    case .hostQuit:
        await HostSignaling().shutdown(engine: host.engine)
    }
    await host.engine.close()

    #expect(host.display.current == native)
    #expect(host.display.switches == [retina1440, native])
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == nil)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
    #expect(!host.sent.contains(SignalingMessage(.sessionEnded(sessionID: "session", reason: .sharedDisplayChanged))))
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostThatCrashedMidSessionRestoresTheModeOnItsNextLaunch() async throws {
    let display = FakeDisplay()
    let recordURL = temporaryRecordURL()
    let crashed = try await MatchHost(display: display, recordURL: recordURL)
    crashed.peer.request(macBook)
    #expect(display.current == retina1440)

    // The next launch finds the display still in the session's mode.
    let relaunched = HostSessionEngine(
        capture: MatchCapture(display: display), access: MatchAccess(),
        displayModes: SessionDisplayModes(control: display, recordURL: recordURL),
        makePeer: { _, _ in MatchPeer() }, send: { _ in }
    )
    #expect(display.current == native)
    #expect(display.switches == [retina1440, native])
    #expect(!FileManager.default.fileExists(atPath: recordURL.path(percentEncoded: false)))
    await relaunched.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func refusedRestoreKeepsTheOriginalAndRetriesWhenTheNextSessionStarts() async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)

    // macOS refuses to switch back when the session ends.
    host.display.acceptsSwitches = false
    await host.engine.close()
    #expect(host.display.current == retina1440)
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == "已为远程会话调整分辨率")
    #expect(FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))

    // The next session puts the original mode back before sharing the display, and remembers which one it was.
    host.display.acceptsSwitches = true
    let next = MatchPeer()
    let engine = HostSessionEngine(
        capture: host.capture, access: MatchAccess(),
        displayModes: SessionDisplayModes(control: host.display, recordURL: host.recordURL),
        makePeer: { _, _ in next }, send: { _ in }
    )
    #expect(host.display.current == native)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
    await engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func refusedRestoreIsRetriedByTheSameHostBeforeTheNextSession() async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)
    host.display.acceptsSwitches = false
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "session", reason: .peerEnded)))
    #expect(host.display.current == retina1440)

    host.display.acceptsSwitches = true
    try await host.engine.receive(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    #expect(host.display.current == native)
    #expect(host.capture.startedSizes.last == CGSize(width: 1920, height: 1080))
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == nil)

    // A later switch still records the user's own mode, not the one the failed restore left behind.
    await host.peer.onPathChange?(.direct)
    host.peer.onInput?(.opened)
    host.peer.request(ControllerScreen(width: 1680, height: 1050, scale: 1))
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "next", reason: .peerEnded)))
    #expect(host.display.current == native)
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func displayUnpluggedMidSessionGetsItsModeBackWhenItReturns() async throws {
    let host = try await MatchHost()
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)

    host.display.current = nil
    host.capture.reportConfigurationChange()
    // An unplugged shared display pauses capture instead of ending the session (DKS-271).
    try await eventually { host.engine.captureInterruption == .displayDisconnected && !host.capture.capturing }
    #expect(host.engine.state == .direct)
    #expect(FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))

    // The controller leaves while the display is still unplugged, so there is nothing to restore yet.
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "session", reason: .peerEnded)))
    #expect(FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))

    // Plugged back in, still in the session's mode: the next session restores it before sharing.
    host.display.current = retina1440
    try await host.engine.receive(SignalingMessage(.sessionStarted(sessionID: "next", iceServers: [])))
    #expect(host.display.current == native)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
    await host.engine.close()
}

@MainActor private func matchAnotherDisplayWhileTheFirstIsUnplugged() async throws -> (MatchHost, FakeDisplay) {
    let host = try await MatchHost()
    let first = host.display
    let second = FakeDisplay(current: fourByThree, id: 2)
    first.secondaryDisplay = second

    host.peer.request(macBook)
    try await host.waitForCapture(starts: 2)
    first.current = nil
    host.capture.reportConfigurationChange()
    try await eventually { host.engine.captureInterruption == .displayDisconnected }
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "session", reason: .peerEnded)))

    host.capture.share(second)
    try await host.engine.receive(SignalingMessage(.sessionStarted(sessionID: "second", iceServers: [])))
    await host.peer.onPathChange?(.direct)
    host.peer.onInput?(.opened)
    host.peer.request(macBook)
    try await host.waitForCapture(starts: 4)
    return (host, second)
}

@Test(.timeLimit(.minutes(1))) @MainActor func unpluggedDisplayKeepsItsRestoreAcrossAnotherDisplaysSession() async throws {
    let (host, second) = try await matchAnotherDisplayWhileTheFirstIsUnplugged()
    #expect(second.current == retina1440)
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "second", reason: .peerEnded)))
    #expect(second.current == fourByThree)

    host.display.current = retina1440
    try await host.engine.receive(SignalingMessage(.sessionStarted(sessionID: "third", iceServers: [])))
    #expect(host.display.current == native)
    #expect(second.current == fourByThree)
    await host.engine.close()
}

enum DisplayRestoreBoundary: String, CaseIterable, Sendable {
    case sessionStart, sessionEnd, hostLaunch
}

@Test(.timeLimit(.minutes(1)), arguments: DisplayRestoreBoundary.allCases)
@MainActor func hostRestoresBothReconnectedDisplays(at boundary: DisplayRestoreBoundary) async throws {
    let (host, second) = try await matchAnotherDisplayWhileTheFirstIsUnplugged()

    if boundary != .sessionEnd {
        // Keep both restores pending until the next session or launch.
        second.current = nil
        try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "second", reason: .peerEnded)))
        second.current = retina1440
    }
    host.display.current = retina1440

    var relaunched: HostSessionEngine?
    switch boundary {
    case .sessionStart:
        try await host.engine.receive(SignalingMessage(.sessionStarted(sessionID: "third", iceServers: [])))
        #expect(host.capture.startedSizes.last == CGSize(width: 1440, height: 1080))
    case .sessionEnd:
        try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "second", reason: .peerEnded)))
    case .hostLaunch:
        relaunched = HostSessionEngine(
            capture: MatchCapture(display: second), access: MatchAccess(),
            displayModes: SessionDisplayModes(control: host.display, recordURL: host.recordURL),
            makePeer: { _, _ in MatchPeer() }, send: { _ in }
        )
    }
    #expect(host.display.current == native)
    #expect(second.current == fourByThree)
    await relaunched?.close()
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func refusedRestoreDoesNotPreventAnotherDisplayFromRestoring() async throws {
    let (host, second) = try await matchAnotherDisplayWhileTheFirstIsUnplugged()
    host.display.current = retina1440
    host.display.acceptsSwitches = false
    try await host.engine.receive(SignalingMessage(.sessionEnded(sessionID: "second", reason: .peerEnded)))
    #expect(second.current == fourByThree)
    #expect(host.display.current == retina1440)

    host.display.acceptsSwitches = true
    try await host.engine.receive(SignalingMessage(.sessionStarted(sessionID: "third", iceServers: [])))
    #expect(host.display.current == native)
    #expect(second.switches == [retina1440, fourByThree])
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func anotherDisplaysPendingRestoreKeepsTheHostMenuNotice() async throws {
    let (host, second) = try await matchAnotherDisplayWhileTheFirstIsUnplugged()
    host.display.current = retina1440

    // The shared display follows the mode chosen on the Mac mini.
    second.current = small1280
    host.capture.reportConfigurationChange()
    try await host.waitForCapture(starts: 5)
    #expect(host.engine.displayMatch == HostDisplayMatch(.changedOnHost))
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == "已为远程会话调整分辨率")

    await host.engine.close()
    #expect(host.display.current == native)
    #expect(second.current == small1280)
}

enum ReconnectedDisplayDuringSession: String, CaseIterable, Sendable {
    case leavingFullScreen, becomingPrimary, leavingFullScreenAfterPrimaryChange
}

@Test(.timeLimit(.minutes(1)), arguments: ReconnectedDisplayDuringSession.allCases)
@MainActor func reconnectedDisplayKeepsItsPreviousSessionsRestoreDuringTheCurrentSession(
    during action: ReconnectedDisplayDuringSession
) async throws {
    let (host, second) = try await matchAnotherDisplayWhileTheFirstIsUnplugged()
    host.display.current = retina1440

    if action != .leavingFullScreen {
        host.capture.share(host.display)
        host.capture.reportConfigurationChange()
        try await host.waitForCapture(starts: 5)
        #expect(host.peer.captureStatuses.contains { $0.displayChange == .display })
    }

    if action != .becomingPrimary {
        host.peer.request(nil)
        if action == .leavingFullScreen {
            try await host.waitForCapture(starts: 5)
        }
        #expect(second.current == fourByThree)
    }
    #expect(host.display.current == retina1440)

    await host.engine.close()
    #expect(host.display.current == native)
    #expect(second.current == fourByThree)
}

@Test @MainActor func hostRestoresTheSingleDisplayRecordWrittenByAnEarlierVersion() async throws {
    struct LegacyRecord: Encodable {
        let display: CGDirectDisplayID
        let original: DisplayMode
        let applied: DisplayMode
    }

    let display = FakeDisplay(current: retina1440)
    let recordURL = temporaryRecordURL()
    let record = LegacyRecord(display: display.id, original: native, applied: retina1440)
    try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(record).write(to: recordURL)

    let host = HostSessionEngine(
        capture: MatchCapture(display: display), access: MatchAccess(),
        displayModes: SessionDisplayModes(control: display, recordURL: recordURL),
        makePeer: { _, _ in MatchPeer() }, send: { _ in }
    )
    #expect(display.current == native)
    await host.close()
}

@Test @MainActor func nextLaunchLeavesAModeThatMacOSOrSomeoneAlreadyChanged() async throws {
    let display = FakeDisplay()
    let recordURL = temporaryRecordURL()
    let crashed = try await MatchHost(display: display, recordURL: recordURL)
    crashed.peer.request(macBook)
    // macOS puts the user's mode back when the host process ends; then someone picks another one.
    display.current = small1280

    let relaunched = HostSessionEngine(
        capture: MatchCapture(display: display), access: MatchAccess(),
        displayModes: SessionDisplayModes(control: display, recordURL: recordURL),
        makePeer: { _, _ in MatchPeer() }, send: { _ in }
    )
    #expect(display.current == small1280)
    #expect(display.switches == [retina1440])
    #expect(!FileManager.default.fileExists(atPath: recordURL.path(percentEncoded: false)))
    await relaunched.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func controllerStatisticsLearnWhyTheHostKeptItsMode() async throws {
    let host = try await MatchHost(display: FakeDisplay(modes: [native, fourByThree]))
    host.peer.request(macBook)

    let deadline = ContinuousClock.now + .seconds(8)
    while host.peer.diagnostics.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(host.peer.diagnostics.last?.displayMatch == HostDisplayMatch(.noSuitableMode))
    #expect(host.engine.sessionDiagnosticsText?.contains("主机分辨率匹配：共享显示器没有宽高比相差 3% 以内的模式") == true)
    await host.engine.close()
}

@Test(.timeLimit(.minutes(1))) @MainActor func refusedSwitchKeepsTheModeAndSaysWhy() async throws {
    let display = FakeDisplay()
    display.acceptsSwitches = false
    let host = try await MatchHost(display: display)
    host.peer.request(macBook)

    #expect(host.engine.displayMatch == HostDisplayMatch(.switchFailed))
    #expect(display.current == native)
    #expect(host.capture.startedSizes.count == 1)
    #expect(host.engine.menuStatus(goService: .connected).displayAdjustment == nil)
    #expect(!FileManager.default.fileExists(atPath: host.recordURL.path(percentEncoded: false)))
    await host.engine.close()
}
