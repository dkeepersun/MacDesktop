import Foundation
import Observation
import RemoteCore

/// The host's first steps (DKS-510): it signs in and connects to the Go service before it checks permissions or
/// turns on launch at login. Decides at launch whether the setup window opens, and which step it shows.
@MainActor @Observable public final class HostOnboarding {
    public enum Step: Equatable, Sendable {
        /// No device credential: the setup window shows only the sign-in step.
        case signIn
        /// Signed in, and waiting for the Go service to accept the registration with the new credential.
        case connecting
        /// The rest of the setup: permissions, launch at login, automatic login, screen lock.
        case setUp
    }

    private let account: AccountSignIn
    private let signaling: HostSignaling
    private let engine: HostSessionEngine
    private let loginItem: HostLoginItemSettings
    private let legacyApp: HostLegacyApp
    private let connect: @MainActor () -> Void
    private let showSetup: @MainActor () -> Void
    private let sleep: @MainActor (Duration) async throws -> Void
    /// The credential the host found in the keychain at launch: it connected with it before, so the host does not
    /// wait for the Go service to set up the rest.
    private let restoredCredential: String?
    @ObservationIgnored private var lastStep: Step?
    /// The problems the host had when it last looked: only a problem that is not in here opens the setup window.
    @ObservationIgnored private var knownProblems: Set<Problem> = []
    /// The connecting step waited 15 seconds without an answer from the Go service.
    private var connectingTimedOut = false
    @ObservationIgnored private var connectingTimeout: Task<Void, Never>?

    public init(
        account: AccountSignIn, signaling: HostSignaling, engine: HostSessionEngine,
        loginItem: HostLoginItemSettings, legacyApp: HostLegacyApp,
        connect: @escaping @MainActor () -> Void, showSetup: @escaping @MainActor () -> Void,
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.account = account
        self.signaling = signaling
        self.engine = engine
        self.loginItem = loginItem
        self.legacyApp = legacyApp
        self.connect = connect
        self.showSetup = showSetup
        self.sleep = sleep
        restoredCredential = account.credential?.credential
    }

    public var step: Step {
        guard let credential = account.credential?.credential else { return .signIn }
        return credential == restoredCredential || credential == signaling.acceptedCredential ? .setUp : .connecting
    }

    /// Why the host has not connected with its new credential yet; `nil` while it is still trying, for up to
    /// 15 seconds.
    public var connectionProblem: String? {
        guard step == .connecting else { return nil }
        let checkNetwork = "请检查本机网络，或修改 Go 服务地址。"
        return switch signaling.connectionState {
        case .unavailable(HostSignaling.invalidAddressReason): "Go 服务地址无效，请修改 Go 服务地址。"
        case let .reconnecting(reason), let .unavailable(reason):
            // The Go service itself refused or failed: this Mac's network is fine (DKS-577).
            if let explanation = GoServiceNetworkFailure(reason: reason)?.goServiceSideExplanation {
                "\(explanation)。"
            } else {
                "连不上 Go 服务：\(reason)。\(checkNetwork)"
            }
        case .upgradeRequired: updateRequirement
        case .connecting, .connected: connectingTimedOut ? "15 秒内没等到 Go 服务的回应。\(checkNetwork)" : nil
        case .signedOut, .accountRequired: nil
        }
    }

    /// The Go service refuses this version of the host, right after signing in or later: the setup window's first
    /// step says 「需要更新主机」 and offers 「检查更新…」 first (DKS-543).
    public var needsAppUpdate: Bool { updateRequirement != nil }

    /// What the Go service asks for, under 「需要更新主机」.
    public var updateRequirement: String? {
        guard step != .signIn, case let .upgradeRequired(minimumAppVersion) = signaling.connectionState else { return nil }
        return "主机版本过低，\(SignalingExit.upgradePrompt(minimumAppVersion: minimumAppVersion))。"
    }

    /// Something the owner should handle in the setup window: the menu marks its 「打开主机窗口…」 item (DKS-521).
    /// Signed out or missing a permission opens the window by itself; an old Host.app, a login item that could
    /// not be registered (DKS-506) or an outdated host (DKS-543) does not.
    public var needsAttention: Bool {
        step != .setUp || engine.permissions.requiresGuidance || legacyApp.isPresent || loginItem.updateFailed
            || needsAppUpdate
    }

    /// What keeps the host from working until the owner acts, and so opens the setup window by itself.
    private enum Problem: Hashable {
        case signedOut, screenRecording, accessibility
    }

    /// While screen recording is being checked, it keeps the problem it had before the check.
    private var problems: Set<Problem> {
        switch step {
        case .signIn: return [.signedOut]
        case .connecting: return []
        case .setUp: break
        }
        let permissions = engine.permissions
        var problems: Set<Problem> = permissions.accessibility ? [] : [.accessibility]
        switch permissions.screenRecording {
        case .missing, .needsRestart: problems.insert(.screenRecording)
        case .checking: if knownProblems.contains(.screenRecording) { problems.insert(.screenRecording) }
        case .available: break
        }
        return problems
    }

    /// Opens the setup window if anything needs it, and connects. A signed-in host registers in the background and
    /// opens the window only for a missing permission. From then on the window opens by itself only for a new
    /// problem, so once the owner has closed it, it stays closed until a sign-out or a revoked permission.
    public func launch() {
        signaling.onSignInRequired = { [weak self] in self?.signInRequired() }
        loginItem.updateOnLaunch()
        lastStep = step
        if step == .setUp { beginSetUp() }
        showSetupForNewProblems()
        followStep()
        connect()
    }

    public func retry() {
        connect()
        waitForTheGoService()
    }

    private func beginSetUp() {
        engine.startPermissionChecks()
        loginItem.turnOnAfterFirstSignIn()
    }

    /// Gives the Go service 15 seconds to accept the new credential.
    private func waitForTheGoService() {
        connectingTimeout?.cancel()
        connectingTimeout = nil
        connectingTimedOut = false
        guard step == .connecting else { return }
        connectingTimeout = Task { [weak self, sleep] in
            do { try await sleep(.seconds(15)) } catch { return }
            guard let self, !Task.isCancelled, self.step == .connecting else { return }
            self.connectingTimedOut = true
        }
    }

    /// Follows the step and the permissions.
    private func followStep() {
        withObservationTracking {
            _ = step
            _ = engine.permissions
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let current = self.step
                if current != self.lastStep { self.waitForTheGoService() }
                if current == .setUp, self.lastStep != .setUp { self.beginSetUp() }
                // Signed out again: no permission checks until the next sign-in.
                if current == .signIn, self.lastStep != .signIn { self.engine.stopPermissionChecks() }
                self.lastStep = current
                self.showSetupForNewProblems()
                self.followStep()
            }
        }
    }

    /// The Go service refused the host's sign-in (`4007`): the window opens even when the host was signed out
    /// already.
    private func signInRequired() {
        knownProblems.remove(.signedOut)
        showSetupForNewProblems()
    }

    private func showSetupForNewProblems() {
        let current = problems
        if !current.isSubset(of: knownProblems) { showSetup() }
        knownProblems = current
    }
}
