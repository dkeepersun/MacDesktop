import CoreGraphics
import Foundation
@testable import HostCore
import Network
import Observation
import RemoteCore
import Security
import Testing
import TestSupport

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
    // Nothing checked yet, so the menu lists no permission (DKS-547).
    #expect(!menu.showsPermissionDetails)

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
    // The window says 「需要更新主机」 and offers 「检查更新…」 first (DKS-543).
    #expect(host.onboarding.needsAppUpdate)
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
    #expect(!host.onboarding.needsAppUpdate)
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
    // The menu marks it, and the setup window shows why when the owner opens it (DKS-521).
    #expect(host.windowsShown == 0)
    #expect(host.onboarding.needsAttention)

    access.statusAfterRegister = .enabled
    access.registrationFails = false
    let next = try OnboardingFixture(storage: storage, defaults: host.defaults, loginItemAccess: access)
    next.launch()
    #expect(access.actions == [.register, .register])
    #expect(next.loginItem.isEnabled)
    await host.signaling.shutdown(engine: host.engine)
    await next.signaling.shutdown(engine: next.engine)
}

/// DKS-541: the setup window and the menu bar say the kind of network failure in Chinese, the way the controller
/// does; the system's own wording, in English with its error code, stays in the diagnostic log.
@Test(.timeLimit(.minutes(1)), arguments: [
    (NWError.posix(.ETIMEDOUT) as any Error, "连接超时"),
    (URLError(.timedOut), "连接超时"),
    (NWError.dns(-65554), "地址解析失败"),
    (URLError(.cannotFindHost), "地址解析失败"),
    (NWError.posix(.ECONNREFUSED), "Go 服务拒绝连接"),
    (URLError(.cannotConnectToHost), "Go 服务拒绝连接"),
    (NWError.tls(errSSLUnknownRootCert), "证书验证失败"),
    (URLError(.serverCertificateUntrusted), "证书验证失败"),
    (NWError.tls(errSSLPeerProtocolVersion), "TLS 握手失败"),
    (NWError.posix(.ENETUNREACH), "网络连接已中断"),
    (NWError.posix(.EACCES), "未知网络错误"),
])
@MainActor func hostSaysWhyItCannotReachTheGoServiceInChinese(error: any Error, reason: String) async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .later
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")

    try await host.goService.nextConnection().end(error)
    try await waitUntil { host.onboarding.connectionProblem != nil }
    let problem = try #require(host.onboarding.connectionProblem)
    #expect(problem == "连不上 Go 服务：\(reason)。请检查本机网络，或修改 Go 服务地址。")
    let menu = host.engine.menuStatus(goService: host.signaling.connectionState).goService.detail
    #expect(menu == "正在重连 · 上次：\(reason)")
    let systemWording = error.localizedDescription
    for shown in [problem, menu] {
        #expect(!shown.contains(systemWording))
        let showsAnErrorCode = shown.contains(where: \.isNumber)
        #expect(!showsAnErrorCode)
    }
    await host.signaling.shutdown(engine: host.engine)
}

/// DKS-577: when the Go service closes the connection with 1008 or 1011, the setup window does not send the owner
/// to check this Mac's network; the menu still says the kind.
@Test(.timeLimit(.minutes(1)), arguments: [
    (SignalingCloseError(reason: "invalid signaling message", code: .protocolCode(.policyViolation)),
     "Go 服务拒绝信令", "Go 服务拒绝信令，请联系管理员确认 Go 服务和 App 都是最新版本。"),
    (SignalingCloseError(reason: "could not save device registration", code: .protocolCode(.internalServerError)),
     "Go 服务内部错误", "Go 服务内部错误，请稍后重试；一直这样时请联系管理员。"),
])
@MainActor func hostSaysTheGoServiceItselfRefusedOrFailed(
    error: SignalingCloseError, reason: String, problem: String
) async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .later
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")

    try await host.goService.nextConnection().end(error)
    try await waitUntil { host.onboarding.connectionProblem != nil }
    #expect(host.onboarding.connectionProblem == problem)
    #expect(host.engine.menuStatus(goService: host.signaling.connectionState).goService.detail == "正在重连 · 上次：\(reason)")
    await host.signaling.shutdown(engine: host.engine)
}

@Test(.timeLimit(.minutes(1))) @MainActor func hostThatCannotReachTheGoServiceExplainsWhyAndRetries() async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .later
    host.launch()
    await host.account.signIn(email: "owner@example.com", password: "1")
    #expect(host.onboarding.connectionProblem == nil)

    try await host.goService.nextConnection().end(NWError.posix(.ECONNRESET))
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
    case signedOut, signedOutWithOldHostApp, oldHostApp, loginItemNotReregistered, screenRecordingMissing,
         accessibilityMissing, ready

    var signedIn: Bool { self != .signedOut && self != .signedOutWithOldHostApp }
    /// Signed out or a missing permission: the host cannot work until the owner acts, so the window opens.
    var opensTheSetupWindow: Bool { !signedIn || self == .screenRecordingMissing || self == .accessibilityMissing }
}

/// One rule in `HostOnboarding` opens the setup window at launch (DKS-521): signed out or missing permissions open
/// it, once. An old Host.app or a login item that could not be registered again (DKS-506) only marks the menu.
@Test(.timeLimit(.minutes(1)), arguments: HostLaunchSetup.allCases)
@MainActor func hostOpensTheSetupWindowAtLaunchOnlyWhenItCannotWorkWithoutTheOwner(setup: HostLaunchSetup) async throws {
    let storage = MemoryCredentialStorage()
    if setup.signedIn { try await signIn(storage) }
    let legacy = FakeLegacySystem()
    if setup == .oldHostApp || setup == .signedOutWithOldHostApp {
        legacy.bundles["/Applications/Host.app"] = "com.dkeepersun.macdesktop.host"
    }
    let access = RecordingLoginItemAccess()
    let defaults = TestDefaults()
    if setup == .loginItemNotReregistered {
        defaults.value.set(true, forKey: "hostLoginItemInitialized")
        defaults.value.set("/Applications/Host.app", forKey: "hostLoginItemBundlePath")
        access.status = .enabled
        access.statusAfterRegister = .notRegistered
        access.registrationFails = true
    }
    let host = try OnboardingFixture(
        storage: storage, defaults: defaults, loginItemAccess: access, legacySystem: legacy,
        screenRecordingGranted: setup != .screenRecordingMissing, accessibilityGranted: setup != .accessibilityMissing
    )
    host.launch()
    try await waitUntil { host.engine.permissions.screenRecording != .checking || !setup.signedIn }
    try await waitUntil { host.signaling.acceptedCredential != nil || !setup.signedIn }

    #expect(host.windowsShown == (setup.opensTheSetupWindow ? 1 : 0))
    // The menu marks everything the owner should handle, whether or not the window opened.
    #expect(host.onboarding.needsAttention == (setup != .ready))
    await host.signaling.shutdown(engine: host.engine)
}

/// Once the owner has closed the setup window, it opens again only for a new problem the host cannot work
/// with (DKS-521): a revoked permission or a sign-out.
@Test(.timeLimit(.minutes(1))) @MainActor func closedSetupWindowOpensAgainOnlyForANewProblem() async throws {
    let storage = MemoryCredentialStorage()
    try await signIn(storage)
    let legacy = FakeLegacySystem()
    let host = try OnboardingFixture(storage: storage, legacySystem: legacy, accessibilityGranted: false)
    host.launch()
    try await waitUntil { host.engine.permissions.screenRecording == .available }
    #expect(host.windowsShown == 1)
    #expect(host.onboarding.needsAttention)

    // The owner closes the window without granting accessibility. Later checks still find it missing, and an
    // old Host.app turns up: neither opens the window again.
    host.engine.requestPermission(.screenRecording)
    legacy.bundles["/Applications/Host.app"] = "com.dkeepersun.macdesktop.host"
    host.legacyApp.refresh()
    #expect(host.legacyApp.isPresent)
    await settle()
    #expect(host.windowsShown == 1)

    // Screen recording revoked: a new problem.
    host.permissionAccess.screenRecordingGranted = false
    host.engine.requestPermission(.screenRecording)
    try await waitUntil { host.windowsShown >= 2 }
    #expect(host.windowsShown == 2)
    #expect(host.engine.permissions.screenRecording == .missing)

    // Both granted: nothing left to handle but the old Host.app.
    host.permissionAccess.screenRecordingGranted = true
    host.permissionAccess.accessibilityGranted = true
    host.engine.requestPermission(.accessibility)
    try await waitUntil { host.engine.permissions == HostPermissions(screenRecording: .available, accessibility: true) }
    #expect(host.onboarding.needsAttention)
    legacy.bundles = [:]
    host.legacyApp.refresh()
    #expect(!host.onboarding.needsAttention)

    // Accessibility revoked later on is new again, and so is signing out.
    host.permissionAccess.accessibilityGranted = false
    host.engine.requestPermission(.accessibility)
    try await waitUntil { host.windowsShown >= 3 }
    #expect(host.windowsShown == 3)
    await host.signaling.signOut(engine: host.engine)
    try await waitUntil { host.windowsShown >= 4 }
    #expect(host.windowsShown == 4)
    #expect(host.onboarding.step == .signIn)
    #expect(host.onboarding.needsAttention)
}

/// Signing out stops the permission checks but keeps the last result: a permission that was missing then is not
/// listed in the menu any more, whose 「权限」 row offers signing in instead (DKS-547).
@Test(.timeLimit(.minutes(1))) @MainActor func signingOutWithAPermissionMissingListsNoPermissions() async throws {
    let storage = MemoryCredentialStorage()
    try await signIn(storage)
    let host = try OnboardingFixture(storage: storage, accessibilityGranted: false)
    host.launch()
    try await waitUntil { host.engine.permissions.screenRecording == .available }
    #expect(host.engine.menuStatus(goService: host.signaling.connectionState).showsPermissionDetails)

    await host.signaling.signOut(engine: host.engine)
    try await waitUntil { host.onboarding.step == .signIn }
    await settle()
    // The missing permission is still on record; only the stopped checks keep it out of the menu.
    #expect(!host.engine.permissions.accessibility)
    let menu = host.engine.menuStatus(goService: host.signaling.connectionState)
    #expect(menu.permissions.detail == "登录后检测")
    #expect(!menu.showsPermissionDetails)
}

/// Granting screen recording that takes effect only after a restart passes through a check: that is the same
/// problem, not a new one, so the closed window stays closed.
@Test(.timeLimit(.minutes(1))) @MainActor func screenRecordingThatNeedsARestartIsNotANewProblem() async throws {
    let storage = MemoryCredentialStorage()
    try await signIn(storage)
    let host = try OnboardingFixture(storage: storage, screenRecordingGranted: false)
    host.launch()
    #expect(host.engine.permissions.screenRecording == .missing)
    #expect(host.windowsShown == 1)

    host.probe.deniesScreenRecording = true
    host.permissionAccess.screenRecordingGranted = true
    host.engine.requestPermission(.screenRecording)
    try await waitUntil { host.engine.permissions.screenRecording == .needsRestart }
    #expect(host.onboarding.needsAttention)
    await settle()
    #expect(host.windowsShown == 1)

    // Accessibility revoked next is new: the window opens once more, and only for it.
    host.permissionAccess.accessibilityGranted = false
    host.engine.requestPermission(.accessibility)
    try await waitUntil { host.windowsShown >= 2 }
    #expect(host.windowsShown == 2)
    await host.signaling.shutdown(engine: host.engine)
}

/// Signing in, and waiting for the Go service to accept the credential, still needs the owner: the menu marks it.
@Test(.timeLimit(.minutes(1))) @MainActor func menuMarksTheHostUntilTheGoServiceAcceptsItsSignIn() async throws {
    let host = try OnboardingFixture()
    host.goService.answer = .later
    host.launch()
    #expect(host.onboarding.needsAttention)

    await host.account.signIn(email: "owner@example.com", password: "1")
    let connection = try await host.goService.nextConnection()
    try await waitUntil { host.signaling.connectionState == .connected }
    #expect(host.onboarding.step == .connecting)
    #expect(host.onboarding.needsAttention)

    connection.answerPing()
    try await waitUntil { host.onboarding.step == .setUp }
    try await waitUntil { host.engine.permissions.screenRecording == .available }
    #expect(!host.onboarding.needsAttention)
    #expect(host.windowsShown == 1)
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
    let legacyApp: HostLegacyApp
    let permissionAccess: FakePermissionAccess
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
         accessibilityGranted: Bool = true, connects: Bool = true) throws {
        self.defaults = defaults ?? TestDefaults()
        account = makeAccount(storage)
        // Waits for a retry instead of reconnecting on its own, so a test sees each failure.
        signaling = HostSignaling(account: account, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let probe = PermissionProbe()
        self.probe = probe
        permissionAccess = FakePermissionAccess(screenRecording: screenRecordingGranted,
                                                accessibility: accessibilityGranted)
        engine = HostSessionEngine(
            makeCapture: { probe }, permissionProbe: probe,
            access: permissionAccess, startsPermissionChecks: false,
            makePeer: { _, _ in throw CancellationError() }, send: signaling.send
        )
        self.loginItemAccess = loginItemAccess
        loginItem = HostLoginItemSettings(access: loginItemAccess, defaults: self.defaults.value, bundlePath: installedPath)
        legacyApp = HostLegacyApp(system: legacySystem, currentBundle: URL(fileURLWithPath: installedPath),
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
    let value: UserDefaults = MemoryDefaults()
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
    /// Screen recording granted in System Settings that takes effect only after the host restarts.
    var deniesScreenRecording = false
    private(set) var checks: [HostOnboarding.Step] = []

    func checkScreenRecording() async throws {
        checks.append(onCheck())
        if deniesScreenRecording { throw DisplayCaptureError.screenRecordingDenied }
    }

    func start(displayID: CGDirectDisplayID, configuration: SharedDisplayVideoConfiguration,
               sendingTo sink: any SharedDisplayVideoSink) async throws {
        throw CancellationError()
    }

    func refreshStaticFrame() {}
    func stop() async {}
}

@MainActor private final class FakePermissionAccess: HostPermissionAccess {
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

/// Lets the onboarding react to what just changed: it follows the host's state in tasks on the main actor.
@MainActor private func settle() async {
    for _ in 0..<20 { await Task.yield() }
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
