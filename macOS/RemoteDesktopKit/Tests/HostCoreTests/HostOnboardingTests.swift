import CoreGraphics
import Foundation
@testable import HostCore
import Network
import Observation
import RemoteCore
import Testing

// DKS-510: the host signs in and connects to the Go service first; only then does it check permissions and
// turn on launch at login. DKS-524: the Go service accepts a registration by answering the ping sent after it,
// whatever version it runs.

@Test(.timeLimit(.minutes(1))) @MainActor func signedOutHostOpensSignInWithoutCheckingPermissionsOrTurningOnLaunchAtLogin() async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .later
    host.launch()

    #expect(host.onboarding.step == .signIn)
    #expect(host.windowsShown == 1)
    #expect(host.loginItemAccess.actions.isEmpty)
    // The Go service registers only signed-in hosts, so the host does not try without a credential.
    #expect(host.goService.connections.isEmpty)
    let menu = host.engine.menuStatus(goService: host.signaling.connectionState)
    #expect(menu.goService.detail == "未登录 · 登录…")
    #expect(menu.goService.action == .openSignIn)
    #expect(menu.permissions.detail == "登录后检测")
    #expect(menu.permissions.action == .openSignIn)

    // Signing in registers with the new credential; the Go service has not answered the ping yet.
    await host.account.signIn(email: "owner@example.com", password: "1")
    let connection = try await host.goService.nextConnection()
    try await waitUntil { host.signaling.connectionState == .connected }
    #expect(try await connection.registration().deviceCredential == "CREDENTIAL-1")
    #expect(host.onboarding.step == .connecting)
    #expect(host.probe.checks.isEmpty)
    #expect(host.loginItemAccess.actions.isEmpty)

    // The pong accepts the registration: only now does the host check permissions and turn on launch at login.
    connection.answerPing()
    try await waitUntil { host.onboarding.step == .setUp }
    try await waitUntil { !host.probe.checks.isEmpty }
    #expect(host.probe.checks.allSatisfy { $0 == .setUp })
    try await waitUntil { host.loginItemAccess.actions == [.register] }
    #expect(host.loginItem.isEnabled)
    #expect(host.windowsShown == 1)
    await host.signaling.shutdown(engine: host.engine)
}

/// 4bc9dac, which the Go service on EC2 runs, sends nothing to a host it registers (`shareCodeState` came with
/// DKS-488).
@Test(.timeLimit(.minutes(1))) @MainActor func goServiceThatSendsNothingAfterTheRegistrationStillLetsTheHostSetUp() async throws {
    let host = try OnboardingFixture()
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")

    // The fake Go service never calls `receiving`.
    try await waitUntil { host.onboarding.step == .setUp }
    #expect(host.signaling.acceptedCredential == "CREDENTIAL-1")
    try await waitUntil { host.loginItemAccess.actions == [.register] }
    await host.signaling.shutdown(engine: host.engine)
}

/// The Go service handles the registration before it reads the ping, so a refused one closes the connection and
/// never answers it.
@Test(.timeLimit(.minutes(1))) @MainActor func credentialRefusedRightAfterTheRegistrationGoesBackToSignInWithoutSettingUp() async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .close(SignalingExit.credentialRejected)
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")

    try await waitUntil { host.signaling.connectionState == .signedOut }
    #expect(host.onboarding.step == .signIn)
    #expect(host.signaling.acceptedCredential == nil)
    #expect(host.probe.checks.isEmpty)
    #expect(host.loginItemAccess.actions.isEmpty)
    #expect(host.windowsShown == 2)
}

@Test(.timeLimit(.minutes(1))) @MainActor func upgradeRequiredRightAfterTheRegistrationShowsTheUpgradePrompt() async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .close(SignalingExit.upgradeRequired(minimumAppVersion: "0.3"))
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")

    try await waitUntil { host.onboarding.connectionProblem != nil }
    #expect(host.onboarding.connectionProblem == "主机版本过低，请升级到 0.3 或更高版本。")
    #expect(host.onboarding.step == .connecting)
    #expect(host.signaling.acceptedCredential == nil)
    #expect(host.probe.checks.isEmpty)
}

/// A Go service that neither answers nor closes: after 15 seconds the host says so and offers to retry.
@Test(.timeLimit(.minutes(1))) @MainActor func connectingGivesUpWaitingAfterFifteenSeconds() async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .later
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")
    try await waitUntil { host.signaling.connectionState == .connected }
    try await waitUntil { host.sleeps.waiting == [.seconds(15)] }
    #expect(host.onboarding.connectionProblem == nil)

    host.sleeps.fire()
    try await waitUntil { host.onboarding.connectionProblem != nil }
    #expect(host.onboarding.connectionProblem == "15 秒内没等到 Go 服务的回应。请检查本机网络，或修改 Go 服务地址。")
    #expect(host.onboarding.step == .connecting)

    host.goService.answer = .pong
    host.onboarding.retry()
    try await waitUntil { host.onboarding.step == .setUp }
    #expect(host.onboarding.connectionProblem == nil)
    await host.signaling.shutdown(engine: host.engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func signedInHostRegistersInTheBackgroundWithoutOpeningAWindow() async throws {
    let storage = MemoryCredentialStorage()
    try await signIn(storage)
    let host = try OnboardingFixture(storage: storage)
    host.launch()

    #expect(host.onboarding.step == .setUp)
    let connection = try await host.goService.nextConnection()
    #expect(try await connection.registration().deviceCredential == "CREDENTIAL-1")
    try await waitUntil { host.engine.permissions.screenRecording == .available }
    try await waitUntil { host.signaling.acceptedCredential == "CREDENTIAL-1" }
    #expect(host.windowsShown == 0)
    // A host that signed in before this version turns launch at login on at its first launch.
    #expect(host.loginItemAccess.actions == [.register])

    let next = try OnboardingFixture(storage: storage, defaults: host.defaults, loginItemAccess: host.loginItemAccess)
    next.launch()
    #expect(next.onboarding.step == .setUp)
    #expect(next.loginItemAccess.actions == [.register])
    await host.signaling.shutdown(engine: host.engine)
    await next.signaling.shutdown(engine: next.engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostThatCannotTurnOnLaunchAtLoginTriesAgainAtTheNextLaunch() async throws {
    let storage = MemoryCredentialStorage()
    try await signIn(storage)
    let access = RecordingLoginItemAccess()
    access.statusAfterRegister = .notRegistered
    access.registrationFails = true
    let host = try OnboardingFixture(storage: storage, loginItemAccess: access)
    host.launch()
    #expect(access.actions == [.register])
    #expect(host.loginItem.updateFailed)
    // The setup window shows why.
    #expect(host.windowsShown == 1)

    access.statusAfterRegister = .enabled
    access.registrationFails = false
    let next = try OnboardingFixture(storage: storage, defaults: host.defaults, loginItemAccess: access)
    next.launch()
    #expect(access.actions == [.register, .register])
    #expect(next.loginItem.isEnabled)
    await host.signaling.shutdown(engine: host.engine)
    await next.signaling.shutdown(engine: next.engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostThatCannotReachTheGoServiceExplainsWhyAndRetries() async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .later
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")
    #expect(host.onboarding.connectionProblem == nil)

    try await host.goService.nextConnection().end(NetworkLoss())
    try await waitUntil { host.onboarding.connectionProblem != nil }
    #expect(host.onboarding.step == .connecting)
    #expect(host.onboarding.connectionProblem == "连不上 Go 服务：网络连接已中断。请检查本机网络，或修改 Go 服务地址。")
    #expect(host.probe.checks.isEmpty)

    host.goService.answer = .pong
    host.onboarding.retry()
    let retried = try await host.goService.nextConnection()
    #expect(try await retried.registration().deviceCredential == "CREDENTIAL-1")
    try await waitUntil { host.onboarding.step == .setUp }
    #expect(host.onboarding.connectionProblem == nil)
    await host.signaling.shutdown(engine: host.engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func invalidGoServiceAddressAsksToChangeIt() async throws {
    let host = try OnboardingFixture(connects: false)
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")

    try await waitUntil { host.onboarding.connectionProblem != nil }
    #expect(host.onboarding.connectionProblem == "Go 服务地址无效，请修改 Go 服务地址。")
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func rejectedCredentialReturnsToTheSignInStep(signedInAtLaunch: Bool) async throws {
    let storage = MemoryCredentialStorage()
    if signedInAtLaunch { try await signIn(storage) }
    let host = try OnboardingFixture(storage: storage)
    host.goService.answer = .later
    host.launch()
    if !signedInAtLaunch {
        await host.account.signIn(email: "owner@example.com", password: "1")
    }
    let shownBeforeRejection = host.windowsShown

    try await host.goService.nextConnection().end(SignalingExit.credentialRejected)
    try await waitUntil { host.onboarding.step == .signIn }
    #expect(host.windowsShown == shownBeforeRejection + 1)
    #expect(host.account.state == .signedOut(
        reason: "这台设备的登录已失效，可能已在管理台被移除，或账号密码已重置。请重新登录。"
    ))
    #expect(storage.credential == nil)
    // Signed out again, the host stops checking permissions.
    try await waitUntil {
        host.engine.menuStatus(goService: host.signaling.connectionState).permissions.detail == "登录后检测"
    }

    host.goService.answer = .pong
    await host.account.signIn(email: "owner@example.com", password: "2")
    try await waitUntil { host.onboarding.step == .setUp }
    try await waitUntil {
        host.engine.menuStatus(goService: host.signaling.connectionState).permissions.detail != "登录后检测"
    }
    await host.signaling.shutdown(engine: host.engine)
}

enum HostLaunchSetup: CaseIterable, Sendable {
    case signedOut, signedOutWithOldHostApp, oldHostApp, loginItemNotReregistered, screenRecordingMissing, ready
}

/// One decision opens the setup window at launch: signed out, an old Host.app or a login item that could not be
/// registered again (DKS-506), or missing permissions. It opens once, whatever applies.
@Test(.timeLimit(.minutes(1)), arguments: HostLaunchSetup.allCases)
@MainActor func hostOpensTheSetupWindowAtMostOnceAtLaunch(setup: HostLaunchSetup) async throws {
    let storage = MemoryCredentialStorage()
    if setup != .signedOut, setup != .signedOutWithOldHostApp { try await signIn(storage) }
    let legacy = FakeLegacySystem()
    if setup == .oldHostApp || setup == .signedOutWithOldHostApp {
        legacy.bundles["/Applications/Host.app"] = "com.dkeepersun.macdesktop.host"
    }
    let access = RecordingLoginItemAccess()
    let defaults = try TestDefaults()
    if setup == .loginItemNotReregistered {
        defaults.value.set(true, forKey: "hostLoginItemInitialized")
        defaults.value.set("/Applications/Host.app", forKey: "hostLoginItemBundlePath")
        access.status = .enabled
        access.statusAfterRegister = .notRegistered
        access.registrationFails = true
    }
    let host = try OnboardingFixture(
        storage: storage, defaults: defaults, loginItemAccess: access, legacySystem: legacy,
        screenRecordingGranted: setup != .screenRecordingMissing
    )
    host.launch()
    try await waitUntil { host.engine.permissions.screenRecording != .checking || setup == .signedOut
        || setup == .signedOutWithOldHostApp }

    #expect(host.windowsShown == (setup == .ready ? 0 : 1))
    await host.signaling.shutdown(engine: host.engine)
}

// MARK: - Fakes

private let serverAddress = "https://desktop.example:9443"
private let installedPath = "/Applications/MacDesktop Host.app"

@MainActor private struct OnboardingFixture {
    let defaults: TestDefaults
    let account: AccountSignIn
    let signaling: HostSignaling
    let engine: HostSessionEngine
    let probe: PermissionProbe
    let loginItemAccess: RecordingLoginItemAccess
    let loginItem: HostLoginItemSettings
    let goService = GoService()
    let onboarding: HostOnboarding
    /// The 15 seconds the connecting step waits; they pass only when a test says so.
    let sleeps = ManualSleeps()
    private let windows = WindowCount()
    var windowsShown: Int { windows.count }

    /// `connects: false` stands for a Go service address the host cannot make a connection to.
    init(storage: MemoryCredentialStorage = MemoryCredentialStorage(), defaults: TestDefaults? = nil,
         loginItemAccess: RecordingLoginItemAccess = RecordingLoginItemAccess(),
         legacySystem: FakeLegacySystem = FakeLegacySystem(), screenRecordingGranted: Bool = true,
         connects: Bool = true) throws {
        self.defaults = try defaults ?? TestDefaults()
        account = makeAccount(storage)
        // Waits for a retry instead of reconnecting on its own, so a test sees each failure.
        signaling = HostSignaling(account: account, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let probe = PermissionProbe()
        self.probe = probe
        engine = HostSessionEngine(
            makeCapture: { probe }, permissionProbe: probe,
            access: FakePermissionAccess(screenRecording: screenRecordingGranted), startsPermissionChecks: false,
            makePeer: { _, _ in throw CancellationError() }, send: signaling.send
        )
        self.loginItemAccess = loginItemAccess
        loginItem = HostLoginItemSettings(access: loginItemAccess, defaults: self.defaults.value, bundlePath: installedPath)
        let legacyApp = HostLegacyApp(system: legacySystem, currentBundle: URL(fileURLWithPath: installedPath),
                                      homeDirectory: URL(fileURLWithPath: "/Users/someone"))
        let engine = engine, signaling = signaling, goService = goService, windows = windows, sleeps = sleeps
        onboarding = HostOnboarding(
            account: account, signaling: signaling, engine: engine, loginItem: loginItem, legacyApp: legacyApp,
            connect: {
                signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
                    connects ? goService.connect() : nil
                }
            },
            showSetup: { windows.count += 1 },
            sleep: { try await sleeps.sleep($0) }
        )
        let onboarding = onboarding
        probe.onCheck = { onboarding.step }
    }

    func launch() { onboarding.launch() }
}

@MainActor @Observable private final class WindowCount {
    var count = 0
}

@MainActor private func signIn(_ storage: MemoryCredentialStorage) async throws {
    let account = makeAccount(storage)
    await account.signIn(email: "owner@example.com", password: "1")
    try #require(storage.credential != nil)
}

@MainActor private func makeAccount(_ storage: MemoryCredentialStorage) -> AccountSignIn {
    AccountSignIn(device: AccountDevice(role: .host, installationID: "host-1", name: "Mac mini"),
                  serverAddress: serverAddress, storage: storage, makeService: { _ in FakeAccountService() })
}

private struct FakeAccountService: AccountService {
    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount {
        // The Go service issues a new credential at every sign-in; the password names it here.
        SignedInAccount(account: Account(id: "ACCOUNT", email: email), deviceCredential: "CREDENTIAL-\(password)")
    }
}

private struct NetworkLoss: LocalizedError {
    var errorDescription: String? { "网络连接已中断" }
}

private final class MemoryCredentialStorage: DeviceCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredDeviceCredential?

    var credential: StoredDeviceCredential? { lock.withLock { stored } }

    func load() -> StoredDeviceCredential? { lock.withLock { stored } }

    func save(_ credential: StoredDeviceCredential) -> Bool {
        lock.withLock { stored = credential }
        return true
    }

    func clear() -> Bool {
        lock.withLock { stored = nil }
        return true
    }
}

private final class TestDefaults {
    private let suite = "HostOnboardingTests.\(UUID())"
    let value: UserDefaults

    init() throws {
        value = try #require(UserDefaults(suiteName: suite))
    }

    deinit { value.removePersistentDomain(forName: suite) }
}

/// The Go service: hands out one connection per attempt. Like 4bc9dac, it sends a host nothing after registering it.
@MainActor @Observable private final class GoService {
    /// What the Go service does with the registration on the next connection.
    enum Answer {
        /// Registers the host and answers the ping that follows.
        case pong
        /// Registers the host, but answers the ping only when the test calls `answerPing()`.
        case later
        /// Refuses the registration and closes the connection before it reads the ping.
        case close(any Error)
    }

    @ObservationIgnored var answer = Answer.pong
    private(set) var connections: [GoServiceConnection] = []
    @ObservationIgnored private var handedOut = 0

    func connect() -> GoServiceConnection {
        let connection = GoServiceConnection(answer: answer)
        connections.append(connection)
        return connection
    }

    /// The next connection the host opened, in order.
    func nextConnection() async throws -> GoServiceConnection {
        let index = handedOut
        try await waitUntil { self.connections.count > index }
        handedOut += 1
        return connections[index]
    }
}

@MainActor @Observable private final class GoServiceConnection: SignalingConnection {
    @ObservationIgnored private let answer: GoService.Answer
    @ObservationIgnored private let ended = AsyncStream.makeStream(of: Void.self)
    @ObservationIgnored private let pong = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    @ObservationIgnored private var exit: (any Error)?
    private(set) var sent: [SignalingMessage] = []

    init(answer: GoService.Answer) { self.answer = answer }

    /// The registration the host sent on this connection.
    func registration() async throws -> SignalingMessage {
        try await waitUntil { !self.sent.isEmpty }
        return sent[0]
    }

    func answerPing() { pong.continuation.yield() }

    func end(_ error: any Error) {
        exit = error
        finish()
    }

    func send(_ message: SignalingMessage) async throws { sent.append(message) }

    func ping() async throws {
        if case .pong = answer { return }
        for await _ in pong.stream { return }
        throw CancellationError()
    }

    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage _: SignalingMessage?) async { finish() }

    func abort() { finish() }

    func run(registering register: @MainActor () async throws -> Void,
             receiving _: @MainActor (SignalingMessage) async throws -> Void) async throws {
        try await register()
        if case let .close(error) = answer {
            finish()
            throw error
        }
        for await _ in ended.stream {}
        throw exit ?? CancellationError()
    }

    private func finish() {
        ended.continuation.finish()
        pong.continuation.finish()
    }
}

/// Holds each sleep until the test lets it end.
@MainActor @Observable private final class ManualSleeps {
    /// The sleeps waiting now, by length.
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

/// Records the setup step each time the host checks screen recording (the 64 × 64 capture).
@MainActor @Observable private final class PermissionProbe: DisplayCapture {
    let displayBounds: CGRect? = nil
    let mainDisplay: SharedDisplayConfiguration? = nil
    let frameCounts = CaptureFrameCounts()
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    var onCheck: @MainActor () -> HostOnboarding.Step = { .signIn }
    private(set) var checks: [HostOnboarding.Step] = []

    func checkScreenRecording() async throws { checks.append(onCheck()) }

    func start(displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
               sendingTo sink: any SharedDisplayVideoSink) async throws {
        throw CancellationError()
    }

    func refreshStaticFrame() {}
    func stop() async {}
}

@MainActor private final class FakePermissionAccess: HostPermissionAccess {
    let screenRecordingGranted: Bool
    let accessibilityGranted = true

    init(screenRecording: Bool) { screenRecordingGranted = screenRecording }

    func requestAuthorization(_ permission: PrivacySettings) {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
    func openSettings(_ url: URL) {}
}

@MainActor @Observable private final class RecordingLoginItemAccess: HostLoginItemAccess {
    enum Action { case register, unregister }
    struct Denied: Error {}

    var status = HostLoginItemStatus.notRegistered
    var statusAfterRegister = HostLoginItemStatus.enabled
    var registrationFails = false
    private(set) var actions: [Action] = []

    func register() throws {
        actions.append(.register)
        status = statusAfterRegister
        if registrationFails { throw Denied() }
    }

    func unregister() throws {
        actions.append(.unregister)
        status = .notRegistered
    }

    func openSettings() {}
}

@MainActor private final class FakeLegacySystem: HostLegacyAppSystem {
    var bundles: [String: String] = [:]

    func bundleIdentifier(at url: URL) -> String? { bundles[url.path] }
    func isRunning(at url: URL) -> Bool { false }
    func quit(at url: URL) -> Bool { false }
    func moveToTrash(_ url: URL) throws {}
}

/// Waits for observable state to change, without polling.
@MainActor private func waitUntil(timeout: Duration = .seconds(20), _ condition: @escaping @MainActor () -> Bool) async throws {
    let changes = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let timer = Task {
        try? await Task.sleep(for: timeout)
        changes.continuation.finish()
    }
    defer { timer.cancel() }
    var iterator = changes.stream.makeAsyncIterator()
    while !withObservationTracking(condition, onChange: { changes.continuation.yield() }) {
        guard await iterator.next() != nil else {
            try #require(condition(), "timed out")
            return
        }
    }
}
