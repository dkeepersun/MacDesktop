import CoreGraphics
import Foundation
import HostCore
import Network
import Observation
import RemoteCore
import Testing

// MARK: - When the host installs an update (DKS-504)

/// What happened, in order: the session engine's steps and Sparkle's installation.
@MainActor private final class UpdateLog {
    private(set) var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

/// Stands in for Sparkle: records that the host started it.
@MainActor private final class FakeUpdater: HostUpdater {
    private(set) var startCount = 0
    private(set) var checkCount = 0

    func start(delegate: HostUpdates) { startCount += 1 }
    func checkForUpdates() { checkCount += 1 }
}

/// The session engine as the update sees it.
@MainActor private final class FakeSessions: HostUpdateSessions {
    var hasSession = false
    var lastSessionActivity: ContinuousClock.Instant?
    private let log: UpdateLog

    init(log: UpdateLog) { self.log = log }

    func beginUpdating() { log.record("updating") }
    func endUpdating() { log.record("not updating") }
    func endSessionForUpdate() async {
        hasSession = false
        log.record("session ended")
    }
}

/// Holds each sleep until the test lets it end.
@MainActor @Observable private final class ManualSleeps {
    private(set) var waiting: [Duration] = []
    @ObservationIgnored private var wakeUps: [AsyncStream<Void>.Continuation] = []

    func sleep(_ duration: Duration) async throws {
        let wakeUp = AsyncStream.makeStream(of: Void.self)
        wakeUps.append(wakeUp.continuation)
        waiting.append(duration)
        defer { waiting.remove(at: waiting.firstIndex(of: duration)!) }
        for await _ in wakeUp.stream { return }
        throw CancellationError()
    }

    func fire() {
        for wakeUp in wakeUps { wakeUp.yield() }
        wakeUps = []
    }
}

@MainActor private final class TestClock {
    var now = ContinuousClock.now
}

private let publicKey = "pfIShU4dEXqPd5ObYNfDBiQWcXozk7estwzTnF9BamQ="

@MainActor private struct UpdateFixture {
    let log = UpdateLog()
    let updater = FakeUpdater()
    let sessions: FakeSessions
    let sleeps = ManualSleeps()
    let clock = TestClock()
    let location = Location()
    let updates: HostUpdates

    @MainActor final class Location {
        var writable = true
    }

    init(publicKey key: String? = publicKey) {
        sessions = FakeSessions(log: log)
        let (clock, sleeps, location) = (clock, sleeps, location)
        updates = HostUpdates(
            publicKey: key, currentVersion: "0.3.0（202611300702）", updater: updater, sessions: sessions,
            canReplaceApp: { location.writable }, now: { clock.now }, sleep: { try await sleeps.sleep($0) }
        )
    }

    /// A downloaded update that Sparkle installs when the closure runs.
    func downloaded(_ version: String = "0.3.1") {
        updates.readyToInstall(version: version) { [log] in log.record("install") }
    }

    func advance(_ duration: Duration) { clock.now += duration }

    /// Ends the sleeps running now and waits for the next ones the host starts.
    func fireAndWait(until condition: @escaping @MainActor () -> Bool) async throws {
        sleeps.fire()
        try await waitUntil(condition)
    }
}

@Test @MainActor func hostWithoutAPublicKeyNeverStartsTheUpdater() {
    for key in [nil, "", "  \n"] {
        let fixture = UpdateFixture(publicKey: key)

        fixture.updates.start()

        #expect(fixture.updater.startCount == 0)
        #expect(fixture.updates.menuDetail == "这个版本没有配置更新")
        #expect(!fixture.updates.canInstallNow)
        #expect(!fixture.updates.needsAttention)
    }
}

@Test @MainActor func hostWithAPublicKeyStartsTheUpdaterOnce() {
    let fixture = UpdateFixture()

    fixture.updates.start()
    fixture.updates.start()

    #expect(fixture.updater.startCount == 1)
}

@Test @MainActor func updateRowFollowsTheUpdate() {
    let fixture = UpdateFixture()
    let updates = fixture.updates
    updates.start()
    #expect(updates.menuDetail == "已是最新")
    #expect(!updates.hasProblem)

    updates.downloading(version: "0.3.1")
    #expect(updates.menuDetail == "正在下载 0.3.1")
    #expect(!updates.canInstallNow)

    fixture.downloaded()
    #expect(updates.menuDetail == "已下载 0.3.1，空闲时安装")
    #expect(updates.canInstallNow)
    // Sparkle's next checks stall while an update waits: nothing it reports replaces the download.
    updates.upToDate()
    updates.downloading(version: "0.3.2")
    #expect(updates.menuDetail == "已下载 0.3.1，空闲时安装")

    updates.installing()
    #expect(updates.menuDetail == "正在安装")
    #expect(!updates.canInstallNow)

    updates.failed("无法连接服务器")
    #expect(updates.menuDetail == "更新失败：无法连接服务器")
    #expect(updates.hasProblem)
    // A pending update or a failed download needs nothing in the host window: the update installs by itself,
    // and Sparkle tries again at its next check.
    #expect(!updates.needsAttention)

    updates.upToDate()
    #expect(updates.menuDetail == "已是最新")
    #expect(!updates.hasProblem)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostNeverInstallsDuringASession() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.sessions.hasSession = true
    fixture.downloaded()

    for _ in 0..<5 {
        try await waitUntil { !fixture.sleeps.waiting.isEmpty }
        fixture.advance(.seconds(3600))
        fixture.sleeps.fire()
        await settle()
    }

    #expect(fixture.log.events == [])
    #expect(fixture.updates.menuDetail == "已下载 0.3.1，空闲时安装")
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostInstallsOnceNobodyAskedForASessionForFiveMinutes() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.sessions.hasSession = true
    fixture.downloaded()
    try await waitUntil { !fixture.sleeps.waiting.isEmpty }

    // The session ends: the five minutes count from then.
    fixture.advance(.seconds(600))
    fixture.sessions.hasSession = false
    fixture.sessions.lastSessionActivity = fixture.clock.now
    try await fixture.fireAndWait { fixture.sleeps.waiting == [.seconds(300)] }

    // Four minutes later a controller asks again, and is refused or not: the wait starts over.
    fixture.advance(.seconds(240))
    fixture.sessions.lastSessionActivity = fixture.clock.now
    try await fixture.fireAndWait { fixture.sleeps.waiting == [.seconds(300)] }
    #expect(fixture.log.events == [])

    fixture.advance(.seconds(299))
    try await fixture.fireAndWait { fixture.sleeps.waiting == [.seconds(1)] }
    #expect(fixture.log.events == [])

    // Idle for five minutes: it reports `updating` and refuses sessions first, then installs.
    fixture.advance(.seconds(1))
    fixture.sleeps.fire()
    try await waitUntil { fixture.log.events == ["updating"] }
    #expect(fixture.updates.menuDetail == "正在安装")
    try await fixture.fireAndWait { fixture.log.events == ["updating", "install"] }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostWaitsFiveMinutesAfterItStarts() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.downloaded()

    // A controller may have asked just before the host started.
    try await waitUntil { fixture.sleeps.waiting == [.seconds(300)] }
    fixture.advance(.seconds(300))
    try await fixture.fireAndWait { fixture.log.events == ["updating"] }
}

@Test(.timeLimit(.minutes(1))) @MainActor func installNowDuringASessionAsksFirstAndEndsTheSession() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.sessions.hasSession = true
    fixture.downloaded()

    #expect(fixture.updates.installNow() == .needsConfirmation)
    await settle()
    #expect(fixture.log.events == [])

    // Confirmed: no new session can start while the current one ends.
    fixture.updates.installNowEndingSession()
    try await waitUntil { fixture.log.events == ["updating", "session ended"] }
    try await fixture.fireAndWait { fixture.log.events == ["updating", "session ended", "install"] }
}

@Test(.timeLimit(.minutes(1))) @MainActor func installNowWithoutASessionInstallsRightAway() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    #expect(fixture.updates.installNow() == .unavailable)
    fixture.downloaded()

    #expect(fixture.updates.installNow() == .started)
    try await waitUntil { fixture.log.events == ["updating"] }
    try await fixture.fireAndWait { fixture.log.events == ["updating", "install"] }
    // The five-minute wait was called off: only the check that the host quits is left.
    try await waitUntil { fixture.sleeps.waiting == [.seconds(120)] }
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostThatCannotReplaceItselfExplainsWhyAndNeverInstalls() async throws {
    let hint = "主机装在当前用户不能修改的位置，自动更新装不上。请用最新的 DMG 或 .pkg 重新安装"
    let fixture = UpdateFixture()
    fixture.location.writable = false
    fixture.updates.start()

    #expect(fixture.updater.startCount == 0)
    #expect(fixture.updates.menuDetail == hint)
    #expect(fixture.updates.hasProblem)
    #expect(fixture.updates.needsAttention)

    // The app was made read-only after the download: the wait ends without installing.
    let later = UpdateFixture()
    later.updates.start()
    later.downloaded()
    try await waitUntil { later.sleeps.waiting == [.seconds(300)] }
    later.location.writable = false
    later.advance(.seconds(300))
    later.sleeps.fire()
    try await waitUntil { later.updates.menuDetail == hint }
    await settle()
    #expect(later.log.events == [])
    #expect(later.updates.installNow() == .unavailable)
    #expect(later.updates.needsAttention)
}

@Test(.timeLimit(.minutes(1))) @MainActor func installThatNeverQuitsTheHostAcceptsSessionsAgain() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.downloaded()
    #expect(fixture.updates.installNow() == .started)
    try await waitUntil { fixture.sleeps.waiting == [.seconds(1)] }
    try await fixture.fireAndWait { fixture.log.events == ["updating", "install"] }
    try await waitUntil { fixture.sleeps.waiting == [.seconds(120)] }

    fixture.sleeps.fire()
    try await waitUntil { fixture.log.events == ["updating", "install", "not updating"] }
    #expect(fixture.updates.menuDetail == "更新失败：安装没有开始，主机下次退出时会再装")
}

@Test(.timeLimit(.minutes(1))) @MainActor func installThatSparkleAbandonsAcceptsSessionsAgain() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.downloaded()
    #expect(fixture.updates.installNow() == .started)
    try await waitUntil { fixture.sleeps.waiting == [.seconds(1)] }
    try await fixture.fireAndWait { fixture.log.events == ["updating", "install"] }

    fixture.updates.failed("更新包的签名不对")
    #expect(fixture.log.events == ["updating", "install", "not updating"])
    #expect(fixture.updates.menuDetail == "更新失败：更新包的签名不对")
    #expect(!fixture.updates.canInstallNow)
}

@Test(.timeLimit(.minutes(1))) @MainActor func updateHandedOverAgainWhileInstallingInstallsOnce() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.downloaded()
    #expect(fixture.updates.installNow() == .started)
    try await waitUntil { fixture.sleeps.waiting == [.seconds(1)] }

    fixture.updates.readyToInstall(version: "0.3.1") { fixture.log.record("second install") }
    #expect(fixture.updates.menuDetail == "正在安装")
    try await fixture.fireAndWait { fixture.log.events == ["updating", "install"] }
}

/// 「卸载 MacDesktop Host…」 (DKS-600): a downloaded update waiting for five idle minutes never installs once the host
/// uninstalls, nor one Sparkle hands over after that, and 「立即安装」 is off. Sparkle would quit the host for it.
@Test(.timeLimit(.minutes(1))) @MainActor func uninstallingHostNeverInstallsAWaitingUpdate() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.downloaded()
    try await waitUntil { fixture.sleeps.waiting == [.seconds(300)] }

    fixture.updates.stopForUninstall()
    try await waitUntil { fixture.sleeps.waiting.isEmpty }
    fixture.advance(.seconds(3600))
    fixture.sleeps.fire()
    fixture.downloaded("0.3.2")
    await settle()

    #expect(fixture.sleeps.waiting.isEmpty)
    #expect(fixture.log.events == [])
    #expect(!fixture.updates.canInstallNow)
    #expect(fixture.updates.installNow() == .unavailable)
    await settle()
    #expect(fixture.log.events == [])
}

/// The five minutes ended just before: the host already reports `updating`, but does not hand the update to Sparkle.
@Test(.timeLimit(.minutes(1))) @MainActor func uninstallingHostStopsAnInstallAboutToStart() async throws {
    let fixture = UpdateFixture()
    fixture.updates.start()
    fixture.downloaded()
    #expect(fixture.updates.installNow() == .started)
    try await waitUntil { fixture.sleeps.waiting == [.seconds(1)] }

    fixture.updates.stopForUninstall()
    fixture.sleeps.fire()
    try await waitUntil { fixture.sleeps.waiting.isEmpty }
    await settle()

    #expect(fixture.log.events == ["updating"])
}

@Test @MainActor func diagnosticsCarryTheUpdateState() {
    let fixture = UpdateFixture()
    let updates = fixture.updates
    updates.start()
    #expect(updates.diagnosticLines == [
        "更新：已是最新", "当前版本：0.3.0（202611300702）", "待安装版本：无",
        "最近一次检查更新：还没有检查过", "最近一次检查的错误：无",
    ])

    updates.checkFinished(at: Date(timeIntervalSince1970: 1_796_000_000), error: "无法连接服务器")
    fixture.downloaded()
    #expect(updates.diagnosticLines == [
        "更新：已下载 0.3.1，空闲时安装", "当前版本：0.3.0（202611300702）", "待安装版本：0.3.1",
        "最近一次检查更新：2026-11-30T00:53:20Z", "最近一次检查的错误：无法连接服务器",
    ])
}

@Test func appInAFolderTheUserCannotWriteCannotBeReplaced() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let app = folder.appending(path: "MacDesktop Host.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.path)
        try? FileManager.default.removeItem(at: folder)
    }
    #expect(HostUpdates.canReplace(appAt: app))

    // `sudo chown -R root` leaves the app read-only for the user.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: app.path)
    #expect(!HostUpdates.canReplace(appAt: app))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    #expect(!HostUpdates.canReplace(appAt: app))
}

// MARK: - The session engine while the host updates

private final class SentMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [SignalingMessage] = []
    var all: [SignalingMessage] { lock.withLock { stored } }
    func append(_ message: SignalingMessage) { lock.withLock { stored.append(message) } }
}

@MainActor private final class UpdateSignalingConnection: SignalingConnection {
    let sent = SentMessages()
    let incoming = AsyncStream.makeStream(of: SignalingMessage.self)

    func send(_ message: SignalingMessage) async throws { sent.append(message) }
    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async {
        incoming.continuation.finish()
    }
    func abort() { incoming.continuation.finish() }
    func ping() async throws {}

    func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        try await register()
        for await message in incoming.stream { try await receive(message) }
    }
}

@MainActor private final class NoCapture: DisplayCapture {
    let displayBounds: CGRect? = nil
    let mainDisplay: SharedDisplayConfiguration? = nil
    let frameCounts = CaptureFrameCounts()
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?

    func checkScreenRecording() async throws { throw DisplayCaptureError.screenRecordingDenied }
    func start(displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration, frameRatePaused: Bool,
               sendingTo sink: any SharedDisplayVideoSink) async throws {
        throw CancellationError()
    }
    func setFrameRatePaused(_ paused: Bool) {}
    func refreshStaticFrame() {}
    func stop() async {}
}

/// Screen recording and accessibility are missing, so every session the engine is asked for ends at once.
@MainActor private struct NoPermissions: HostPermissionAccess {
    let screenRecordingGranted = false
    let accessibilityGranted = false

    func requestAuthorization(_ permission: PrivacySettings) {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
    func openSettings(_ url: URL) {}
}

private func sessionStart(_ id: String) -> SignalingMessage {
    SignalingMessage(.sessionStarted(sessionID: id, iceServers: [], controllerName: "MacBook",
                                     controllerInstallationID: "controller-1", reconnecting: false))
}

private func reportedStates(_ connection: UpdateSignalingConnection) -> [[HostStatus]] {
    connection.sent.all.compactMap { message in
        if case let .hostState(status) = message.payload { status } else { nil }
    }
}

private func endReasons(_ connection: UpdateSignalingConnection) -> [String: DisconnectReason] {
    var reasons: [String: DisconnectReason] = [:]
    for message in connection.sent.all {
        if case let .sessionEnded(id, reason) = message.payload { reasons[id] = reason }
    }
    return reasons
}

@Test(.timeLimit(.minutes(1))) @MainActor func updatingHostReportsItAndRefusesSessions() async throws {
    let clock = TestClock()
    let connection = UpdateSignalingConnection()
    let capture = NoCapture()
    let host = HostSessionEngine(
        makeCapture: { capture }, permissionProbe: capture, access: NoPermissions(), startsPermissionChecks: false,
        secondsSinceLocalInput: { 600 }, now: { clock.now },
        makePeer: { _, _ in throw CancellationError() }, send: { try await connection.send($0) }
    )
    let signaling = Task { try? await host.runSignaling(on: connection, name: "Mac mini", installationID: "host") }
    try await waitUntil { reportedStates(connection).last == [.screenRecordingMissing, .accessibilityMissing] }
    let sessions: any HostUpdateSessions = host
    #expect(sessions.lastSessionActivity == nil)

    // A refused request counts as one.
    clock.now += .seconds(5)
    connection.incoming.continuation.yield(sessionStart("refused"))
    try await waitUntil { endReasons(connection)["refused"] == .hostPermissionsMissing }
    #expect(sessions.lastSessionActivity == clock.now)
    #expect(!sessions.hasSession)

    sessions.beginUpdating()
    try await waitUntil {
        reportedStates(connection).last == [.screenRecordingMissing, .accessibilityMissing, .updating]
    }
    clock.now += .seconds(5)
    connection.incoming.continuation.yield(sessionStart("while-updating"))
    // DKS-595: the refusal says the host is installing an update, not that someone on the Mac mini ended it.
    try await waitUntil { endReasons(connection)["while-updating"] == .hostUpdating }
    #expect(host.state != .connecting)
    #expect(sessions.lastSessionActivity == clock.now)

    // Sparkle gave up: sessions are no longer refused for the update.
    sessions.endUpdating()
    try await waitUntil { reportedStates(connection).last == [.screenRecordingMissing, .accessibilityMissing] }
    connection.incoming.continuation.yield(sessionStart("after"))
    try await waitUntil { endReasons(connection)["after"] == .hostPermissionsMissing }

    connection.abort()
    await signaling.value
}

/// DKS-543: 「检查更新…」 in the host window when the Go service refuses this version opens Sparkle's window, once
/// Sparkle runs and only where this user can replace the app.
@Test @MainActor func checkingForUpdatesNeedsAStartedUpdaterThisUserCanUse() {
    let fixture = UpdateFixture()
    fixture.updates.checkForUpdates()
    #expect(!fixture.updates.canCheckForUpdates)
    #expect(fixture.updater.checkCount == 0)

    fixture.updates.start()
    #expect(fixture.updates.canCheckForUpdates)
    #expect(fixture.updates.unavailableReason == nil)
    fixture.updates.checkForUpdates()
    #expect(fixture.updater.checkCount == 1)

    let unconfigured = UpdateFixture(publicKey: nil)
    unconfigured.updates.start()
    unconfigured.updates.checkForUpdates()
    #expect(!unconfigured.updates.canCheckForUpdates)
    #expect(unconfigured.updates.unavailableReason == HostUpdates.unconfiguredReason)
    #expect(unconfigured.updater.checkCount == 0)

    let readOnly = UpdateFixture()
    readOnly.location.writable = false
    readOnly.updates.start()
    readOnly.updates.checkForUpdates()
    #expect(!readOnly.updates.canCheckForUpdates)
    #expect(readOnly.updates.unavailableReason == HostUpdates.readOnlyLocationReason)
    #expect(readOnly.updater.checkCount == 0)
}

/// Lets the main actor run the tasks the updates scheduled.
@MainActor private func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

/// Waits for the condition to hold, checking whenever the main actor is free.
@MainActor private func waitUntil(timeout: Duration = .seconds(10), _ condition: @escaping @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            try #require(condition(), "timed out")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}
