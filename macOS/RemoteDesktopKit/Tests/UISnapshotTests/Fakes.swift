import AppKit
@testable import ControllerCore
import Foundation
@testable import HostCore
import Network
@testable import RemoteCore
import Testing
import TestSupport

// Fake data for the UI snapshots: no Go service, no screen recording, nothing on screen.

let snapshotServer = "https://desktop.example.com"
let snapshotEmail = "dk@example.com"

final class MemoryCredentialStorage: DeviceCredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredDeviceCredential?

    init(signedIn: Bool = false, credential: String = "CREDENTIAL") {
        if signedIn {
            stored = StoredDeviceCredential(credential: credential, accountID: "ACCOUNT", email: snapshotEmail,
                                            serverAddress: snapshotServer)
        }
    }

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

/// Signs in, refuses, or keeps the sign-in waiting, as a snapshot needs.
struct FakeAccountService: AccountService {
    enum Answer: Sendable {
        case signsIn, waits
        case fails(AccountError)
    }

    let answer: Answer

    func login(email: String, password: String, device: AccountDevice) async throws(AccountError) -> SignedInAccount {
        switch answer {
        case .signsIn:
            return SignedInAccount(account: Account(id: "ACCOUNT", email: email), deviceCredential: "NEW-\(password)")
        case .waits:
            try? await Task.sleep(for: .seconds(3600))
            throw .network("超时")
        case let .fails(error):
            throw error
        }
    }
}

@MainActor func makeAccount(
    _ role: Device.Role, signedIn: Bool, answer: FakeAccountService.Answer = .signsIn
) -> AccountSignIn {
    AccountSignIn(device: AccountDevice(role: role, installationID: "\(role.rawValue)-1", name: "Mac"),
                  serverAddress: snapshotServer, storage: MemoryCredentialStorage(signedIn: signedIn),
                  makeService: { _ in FakeAccountService(answer: answer) })
}

/// Waits until `condition` holds. It polls, since the fixtures also wait on state that is not observable.
@MainActor func waitUntil(
    timeout: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("timed out", sourceLocation: sourceLocation)
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Go service

/// One connection to the fake Go service. It registers, answers the ping, then delivers what a test sends it; it
/// can also refuse the registration or fail like a network.
@MainActor final class FakeConnection: SignalingConnection {
    private let incoming = AsyncStream.makeStream(of: SignalingMessage.self)
    private let registered = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    private let pong = AsyncStream.makeStream(of: Void.self)
    private let failure: (any Error)?
    private let answersPing: Bool
    private(set) var sent: [SignalingMessage] = []

    /// `answersPing: false` stands for a Go service that has not accepted the registration yet (DKS-524).
    init(failure: (any Error)? = nil, answersPing: Bool = true) {
        self.failure = failure
        self.answersPing = answersPing
    }

    func send(_ message: SignalingMessage) async throws { sent.append(message) }
    func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async { finish() }
    func abort() { finish() }

    func ping() async throws {
        guard !answersPing else { return }
        for await _ in pong.stream {}
        throw CancellationError()
    }

    func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        try await register()
        if let failure { throw failure }
        registered.continuation.yield()
        for await message in incoming.stream { try await receive(message) }
        throw CancellationError()
    }

    func waitForRegistration() async {
        var registrations = registered.stream.makeAsyncIterator()
        _ = await registrations.next()
    }

    func deliver(_ message: SignalingMessage) async {
        incoming.continuation.yield(message)
        for _ in 0..<20 { await Task.yield() }
    }

    func finish() {
        incoming.continuation.finish()
        registered.continuation.finish()
        pong.continuation.finish()
    }
}

// MARK: - Controller

@MainActor final class FakeControllerPeer: ControllerSessionPeer {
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
    var statistics = PeerStatistics()

    /// What reached the host over the input channel, for the session window's input checks (DKS-545).
    private(set) var inputSent: [InputMessage] = []

    func sendPointer(_ message: InputMessage) -> Bool { false }
    func sendInput(_ message: InputMessage) -> Bool {
        inputSent.append(message)
        return true
    }
    func sendSessionVideo(_ request: SessionVideoRequest) -> Bool { true }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {}
    func makeAnswer() async throws -> String { "answer" }
    func addRemoteCandidate(_ candidate: ICECandidate) async throws {}
    func readStatistics() async -> PeerStatistics { statistics }
    func close() { pathMonitor.close() }
    func report(_ path: PeerPath) async { await pathMonitor.report(path) }
}

@MainActor final class FakeKeyboard: KeyboardEventTap {
    func start(receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
               interrupted: @escaping @MainActor (KeyboardEventTapInterruption) -> Void) -> Bool { true }
    func stop() {}
}

@MainActor struct FakeControllerAccess: ControllerPermissionAccess {
    let accessibilityGranted: Bool
    func requestAuthorization() {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
    func openSettings(_ url: URL) {}
}

@MainActor final class FakeDisplaySleep: DisplaySleepPrevention {
    func hold() {}
    func release() {}
}

/// A controller engine with a fake Go service, signed in or not, with the hosts and the history a snapshot asks for.
@MainActor final class ControllerFixture {
    let controller: ControllerSessionEngine
    let account: AccountSignIn
    let peer = FakeControllerPeer()
    let defaults: UserDefaults
    private(set) var connections: [FakeConnection] = []
    private var failures: [(any Error)?]

    /// - Parameters:
    ///   - failures: how each connection to the Go service ends; `nil`, and every connection after the list,
    ///     registers.
    ///   - history: when each host was last online and last connected, by installation ID.
    init(signedIn: Bool = true, answer: FakeAccountService.Answer = .signsIn, accessibilityGranted: Bool = true,
         failures: [(any Error)?] = [nil], history: [String: (online: Date?, connected: Date?)] = [:],
         settings: ControllerSessionSettings = ControllerSessionSettings()) {
        defaults = MemoryDefaults()
        if !history.isEmpty {
            let entries = history.mapValues { entry in
                ["lastSeenOnline": entry.online?.timeIntervalSinceReferenceDate,
                 "lastConnected": entry.connected?.timeIntervalSinceReferenceDate].compactMapValues { $0 }
            }
            defaults.set(try! JSONSerialization.data(withJSONObject: entries), forKey: "controllerHostHistory")
        }
        self.failures = failures
        account = makeAccount(.controller, signedIn: signedIn, answer: answer)
        let peer = peer
        var connect: () -> FakeConnection? = { nil }
        controller = ControllerSessionEngine(
            name: "dk 的 MacBook Pro", installationID: "controller-1", makePeer: { _, _ in peer },
            access: FakeControllerAccess(accessibilityGranted: accessibilityGranted),
            makeConnection: { _ in connect() }, account: account, keyboard: FakeKeyboard(),
            sleepUntil: { _ in try await Task.sleep(for: .seconds(3600)) },
            hostHistoryDefaults: defaults, sessionSettings: settings, displaySleep: FakeDisplaySleep()
        )
        connect = { [weak self] in self?.nextConnection() }
    }

    private func nextConnection() -> FakeConnection {
        let connection = FakeConnection(failure: failures.isEmpty ? nil : failures.removeFirst())
        connections.append(connection)
        return connection
    }

    var connection: FakeConnection { connections[connections.count - 1] }

    /// Registers with the fake Go service and receives the host list: the main window's state.
    func connect(hosts: [Device]) async throws {
        controller.connect(to: snapshotServer)
        try await waitUntil { !self.connections.isEmpty }
        await connection.waitForRegistration()
        await connection.deliver(SignalingMessage(.deviceList(hosts)))
        try await waitUntil { if case .connected = self.controller.serverStatus { true } else { false } }
    }

    /// Starts a session with `host` as far as the session window needs.
    func startSession(with host: Device) async throws {
        try #require(await controller.requestSession(with: host))
        await connection.deliver(SignalingMessage(.sessionStarted(sessionID: "session-1", iceServers: [])))
        try await waitUntil { self.peer.onInput != nil }
        await peer.report(.direct)
        controller.setSessionWindowFocused(true)
        controller.setSessionPictureReady(true)
        peer.onInput?(.opened)
        try await waitUntil { self.controller.state.active && self.controller.keyboardCaptureAvailable }
    }

    func finish() {
        for connection in connections { connection.finish() }
    }
}

/// Sparkle without a network, for the controller's 「检查更新…」 (DKS-543).
@MainActor final class FakeControllerUpdater: ControllerUpdater {
    func start(delegate: ControllerUpdates) { delegate.updaterCanCheck = true }
    func checkForUpdates() {}
}

extension ControllerUpdates {
    /// Configured and started, so 「检查更新…」 is enabled as in a release build.
    static func snapshot() -> ControllerUpdates {
        let updates = ControllerUpdates(publicKey: "PUBLIC-KEY", updater: FakeControllerUpdater(), inSession: { false })
        updates.start()
        return updates
    }
}

extension Device {
    static func host(_ name: String, id: String, online: Bool = true, status: [HostStatus] = [],
                     inUseBy: DeviceReference? = nil, shared: Bool = false) -> Device {
        Device(role: .host, name: name, installationID: id, online: online, status: status, inUseBy: inUseBy,
               shared: shared)
    }
}

// MARK: - Host

@MainActor final class FakeHostPermissionAccess: HostPermissionAccess {
    var screenRecordingGranted: Bool
    var accessibilityGranted: Bool

    init(screenRecording: Bool, accessibility: Bool) {
        screenRecordingGranted = screenRecording
        accessibilityGranted = accessibility
    }

    func requestAuthorization(_ permission: PrivacySettings) {}
    func resetAccessibility() async -> AccessibilityResetResult { .reset }
    func openSettings(_ url: URL) {}
}

@MainActor final class FakeCapture: DisplayCapture {
    let displayBounds: CGRect? = nil
    let mainDisplay: SharedDisplayConfiguration? = nil
    let frameCounts = CaptureFrameCounts()
    var onDisplayConfigurationChange: (@MainActor () -> Void)?
    var onCaptureStopped: (@MainActor (any Error) -> Void)?
    let screenRecording: Bool

    init(screenRecording: Bool) { self.screenRecording = screenRecording }

    func checkScreenRecording() async throws {
        if !screenRecording { throw DisplayCaptureError.screenRecordingDenied }
    }

    func start(displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
               sendingTo sink: any SharedDisplayVideoSink) async throws {
        throw CancellationError()
    }

    func refreshStaticFrame() {}
    func stop() async {}
}

@MainActor final class FakeNotifications: HostNotificationAccess {
    let authorization: HostNotificationAuthorization
    init(_ authorization: HostNotificationAuthorization) { self.authorization = authorization }
    func readAuthorization(_ completion: @escaping @Sendable (HostNotificationAuthorization) -> Void) {
        completion(authorization)
    }
    func requestAuthorization() async {}
    func openSettings() {}
    func post(body: String) async {}
}

/// Sparkle without a network: a snapshot reports what it would have done to `HostUpdates` itself.
@MainActor final class FakeUpdater: HostUpdater {
    func start(delegate: HostUpdates) {}
    func checkForUpdates() {}
}

@MainActor final class FakeLoginItemAccess: HostLoginItemAccess {
    var status: HostLoginItemStatus
    let registrationFails: Bool

    init(status: HostLoginItemStatus, registrationFails: Bool = false) {
        self.status = status
        self.registrationFails = registrationFails
    }

    struct Denied: Error {}

    func register() throws {
        if registrationFails { throw Denied() }
        status = .enabled
    }

    func unregister() throws { status = .notRegistered }
    func openSettings() {}
}

@MainActor final class FakeLegacySystem: HostLegacyAppSystem {
    let present: Bool
    init(present: Bool) { self.present = present }
    func bundleIdentifier(at url: URL) -> String? {
        present && url.path == "/Applications/Host.app" ? "com.dkeepersun.macdesktop.host" : nil
    }
    func isRunning(at url: URL) -> Bool { false }
    func quit(at url: URL) -> Bool { false }
    func moveToTrash(_ url: URL) throws {}
}

final class MemoryShareCodes: ShareCodeStorage, @unchecked Sendable {
    private var stored: HostShareCode?
    init(_ code: HostShareCode? = nil) { stored = code }
    func load() -> HostShareCode? { stored }
    func save(_ value: HostShareCode) -> Bool {
        stored = value
        return true
    }
    func clear() -> Bool {
        stored = nil
        return true
    }
}

/// The host with everything its windows read, in the state a snapshot asks for.
@MainActor final class HostFixture {
    struct Setup {
        var signedIn = true
        var answer = FakeAccountService.Answer.signsIn
        var screenRecording = true
        var accessibility = true
        var notifications = HostNotificationAuthorization.authorized
        var loginItem = HostLoginItemStatus.enabled
        var loginItemFails = false
        var autoLoginUser: String? = "dk"
        var screenLock: String? = "screenLock is off"
        var legacyApp = false
        /// `false`: the address does not even make a connection.
        var connects = true
        var connectionFailure: (any Error)?
        var answersPing = true
        var shareCode: String?
        /// Whether this user may replace the app where it is installed, for its updates (DKS-504).
        var appReplaceable = true
        /// 「也给分享码使用者看缩略图」 (DKS-515).
        var thumbnailsToShareCodeUsers = false
    }

    let account: AccountSignIn
    let signaling: HostSignaling
    let engine: HostSessionEngine
    let loginItem: HostLoginItemSettings
    let autoLogin: HostAutoLogin
    let screenLock: HostScreenLockSetting
    let legacyApp: HostLegacyApp
    let onboarding: HostOnboarding
    let updates: HostUpdates
    let defaults: UserDefaults
    private(set) var connections: [FakeConnection] = []

    init(_ setup: Setup = Setup()) async {
        defaults = MemoryDefaults()
        defaults.set(true, forKey: "hostLoginItemInitialized")
        defaults.set(setup.thumbnailsToShareCodeUsers, forKey: "showsScreenThumbnailsToShareCodeUsers")
        account = makeAccount(.host, signedIn: setup.signedIn, answer: setup.answer)
        let codes = setup.shareCode.map { MemoryShareCodes(HostShareCode(code: $0, codeID: "code-1")) } ?? MemoryShareCodes()
        signaling = HostSignaling(account: account, shareCodes: codes, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let capture = FakeCapture(screenRecording: setup.screenRecording)
        let signaling = signaling
        engine = HostSessionEngine(
            makeCapture: { capture }, permissionProbe: capture, notifications: FakeNotifications(setup.notifications),
            access: FakeHostPermissionAccess(screenRecording: setup.screenRecording, accessibility: setup.accessibility),
            startsPermissionChecks: false,
            // The settings show the thumbnail switches; no screenshot is ever taken.
            thumbnails: HostThumbnailing(capture: { throw CancellationError() },
                                         sleep: { _ in try await Task.sleep(for: .seconds(3600)) }, defaults: defaults),
            makePeer: { _, _ in throw CancellationError() }, send: signaling.send
        )
        loginItem = HostLoginItemSettings(access: FakeLoginItemAccess(status: setup.loginItem,
                                                                      registrationFails: setup.loginItemFails),
                                          defaults: defaults, bundlePath: "/Applications/MacDesktop Host.app")
        if setup.loginItemFails { loginItem.setEnabled(true) }
        autoLogin = HostAutoLogin(currentUser: "dk", readAutoLoginUser: { setup.autoLoginUser }, openSettings: { _ in })
        screenLock = HostScreenLockSetting(readStatus: { setup.screenLock }, openSettings: { _ in })
        await screenLock.refresh()
        legacyApp = HostLegacyApp(system: FakeLegacySystem(present: setup.legacyApp),
                                  currentBundle: URL(fileURLWithPath: "/Applications/MacDesktop Host.app"),
                                  homeDirectory: URL(fileURLWithPath: "/Users/dk"))
        updates = HostUpdates(publicKey: "PUBLIC-KEY", currentVersion: "0.3.0（42）", updater: FakeUpdater(),
                              sessions: engine, canReplaceApp: { setup.appReplaceable })
        var connect: () -> Void = {}
        onboarding = HostOnboarding(
            account: account, signaling: signaling, engine: engine, loginItem: loginItem, legacyApp: legacyApp,
            connect: { connect() }, showSetup: {}, sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        )
        let engine = engine
        connect = { [weak self] in
            signaling.connect(engine: engine, name: "Mac mini", installationID: "host-1") {
                guard let self, setup.connects else { return nil }
                let connection = FakeConnection(failure: setup.connectionFailure, answersPing: setup.answersPing)
                self.connections.append(connection)
                return connection
            }
        }
    }

    /// Opens like the app: signed in, it registers and checks the permissions.
    func launch() async throws {
        onboarding.launch()
        updates.start()
        if onboarding.step == .setUp {
            try await waitUntil {
                self.engine.permissions.screenRecording != .checking && self.engine.notificationPermissionStatus != .checking
            }
        }
    }

    func deliver(_ message: SignalingMessage) async throws {
        try await waitUntil { !self.connections.isEmpty }
        await connections[connections.count - 1].waitForRegistration()
        await connections[connections.count - 1].deliver(message)
    }

    func finish() async {
        for connection in connections { connection.finish() }
        await signaling.shutdown(engine: engine)
    }
}

/// Stands in for the engine's session in the menu bar panel: a session needs a WebRTC peer the snapshots do not have.
@MainActor struct FakeMenuSession: HostMenuSession {
    let engine: HostSessionEngine
    let goService: HostGoServiceConnectionState
    var state: HostSessionState
    var controller: String?
    var elapsed: Duration = .seconds(0)
    var roundTripMilliseconds: Double?

    var menuIcon: HostMenuIcon { state.menuIcon }
    var canDisconnectSession: Bool { state.active }
    var menuDisconnectControllerInstallationID: String? { state.active ? "controller-1" : nil }

    func menuStatus(goService: HostGoServiceConnectionState, now: ContinuousClock.Instant) -> HostMenuStatus {
        let real = engine.menuStatus(goService: goService, now: now)
        return HostMenuStatus(
            goService: real.goService, permissions: real.permissions,
            session: state.menuRow(controller: controller, elapsed: elapsed, roundTripMilliseconds: roundTripMilliseconds),
            displayAdjustment: state.active ? HostMenuStatus.displayAdjustedNotice : nil,
            showsPermissionDetails: real.showsPermissionDetails
        )
    }
}
