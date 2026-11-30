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
    @ObservationIgnored private var waitsForPermissions = false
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
        case let .reconnecting(reason), let .unavailable(reason): "连不上 Go 服务：\(reason)。\(checkNetwork)"
        case let .upgradeRequired(minimumAppVersion):
            "主机版本过低，\(SignalingExit.upgradePrompt(minimumAppVersion: minimumAppVersion))。"
        case .connecting, .connected: connectingTimedOut ? "15 秒内没等到 Go 服务的回应。\(checkNetwork)" : nil
        case .signedOut, .accountRequired: nil
        }
    }

    /// Opens the setup window once if anything needs it, and connects. A signed-in host registers in the
    /// background and opens the window only for an old Host.app, a login item it could not register again
    /// (DKS-506) or a missing permission.
    public func launch() {
        signaling.onSignInRequired = { [weak self] in self?.showSetup() }
        loginItem.updateOnLaunch()
        lastStep = step
        if step == .setUp { beginSetUp() }
        if step != .setUp || legacyApp.isPresent || loginItem.updateFailed {
            showSetup()
        } else {
            showSetupOncePermissionsAreKnown()
        }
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

    private func followStep() {
        withObservationTracking {
            _ = step
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let current = self.step
                if current != self.lastStep { self.waitForTheGoService() }
                if current == .setUp, self.lastStep != .setUp {
                    self.beginSetUp()
                    if self.loginItem.updateFailed { self.showSetup() } else { self.showSetupOncePermissionsAreKnown() }
                }
                // Signed out again: no permission checks until the next sign-in.
                if current == .signIn, self.lastStep != .signIn { self.engine.stopPermissionChecks() }
                self.lastStep = current
                self.followStep()
            }
        }
    }

    private func showSetupOncePermissionsAreKnown() {
        let permissions = engine.permissions
        if permissions.requiresGuidance {
            showSetup()
            return
        }
        guard permissions.screenRecording == .checking, !waitsForPermissions else { return }
        waitsForPermissions = true
        withObservationTracking {
            _ = engine.permissions
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.waitsForPermissions = false
                self?.showSetupOncePermissionsAreKnown()
            }
        }
    }
}
