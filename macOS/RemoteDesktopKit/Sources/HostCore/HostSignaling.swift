import Foundation
import Observation
import OSLog
import RemoteCore

public enum HostGoServiceConnectionState: Equatable {
    case connecting, connected
    case reconnecting(reason: String), unavailable(reason: String)
    case upgradeRequired(minimumAppVersion: String?)
    /// Not registered: the owner signed this host out, or the Go service refused its device credential.
    case signedOut
    /// Not registered: the host has not signed in, and the Go service registers only signed-in devices (D-10).
    case accountRequired
}

extension UninstallSignOut {
    /// What the host can sign out of before it uninstalls, as its alert says (DKS-600): nothing without a device
    /// credential or once the Go service took it; otherwise whether the Go service hears it.
    public init(credential: StoredDeviceCredential?, connectionState: HostGoServiceConnectionState) {
        switch connectionState {
        case _ where credential == nil, .signedOut, .accountRequired: self = .notSignedIn
        case .connected: self = .signedIn
        case .connecting, .reconnecting, .unavailable, .upgradeRequired: self = .unreachable
        }
    }
}

/// The host's share code (DKS-488) as the setup window shows it.
public struct HostShareCodeStatus: Equatable, Sendable {
    /// The Go service this host is registered with offers share codes: it said which code is current.
    public var available = false
    /// The current code, as `XXXX-XXXX-XXXX`; `nil` before the host creates one.
    public var code: String?
    /// A new code was asked for and has not arrived yet.
    public var isCreating = false
    /// The last request for a new code did not work.
    public var failed = false

    public init(available: Bool = false, code: String? = nil, isCreating: Bool = false, failed: Bool = false) {
        self.available = available
        self.code = code
        self.isCreating = isCreating
        self.failed = failed
    }
}

/// What the setup window says about the account while the host is not signed in.
public enum HostSignInNotice: Equatable, Sendable {
    /// Signed out, or its credential was refused: the host is offline until it signs in again.
    case offline
}

@MainActor @Observable public final class HostSignaling {
    /// Why the connection cannot be made at all.
    public static let invalidAddressReason = "Go 服务地址无效"
    private static let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "Signaling")
    public private(set) var connectionState = HostGoServiceConnectionState.connecting
    /// The share code a signed-in user of another account adds this host with (DKS-488, DKS-508).
    public private(set) var shareCode: HostShareCodeStatus
    /// The last device credential the Go service accepted: it answered the ping sent after the registration
    /// with it (DKS-524). It refuses a credential by closing the connection before that (`4007`).
    public private(set) var acceptedCredential: String?
    /// The account sign-in. The host registers with the device credential of its sign-in.
    public let account: AccountSignIn?
    /// Called after the Go service refused to register the host without an account or with its device
    /// credential, so the App can show the sign-in step.
    @ObservationIgnored public var onSignInRequired: (@MainActor () -> Void)?
    private let sleep: @MainActor (Duration) async throws -> Void
    private var connection: (any SignalingConnection)?
    private var connectionTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    /// What the last `connect` registered with, so a sign-in can reconnect with its new credential.
    private var lastConnect: (engine: HostSessionEngine, name: String, installationID: String,
                              makeConnection: @MainActor () -> (any SignalingConnection)?)?
    private var registeredCredential: String?
    /// Keeps the share code between launches, so the host shows it without asking the Go service for a new one.
    private let shareCodes: (any ShareCodeStorage<HostShareCode>)?
    private var keptShareCode: HostShareCode?

    public convenience init(account: AccountSignIn? = nil, shareCodes: (any ShareCodeStorage<HostShareCode>)? = nil) {
        self.init(account: account, shareCodes: shareCodes, sleep: { try await Task.sleep(for: $0) })
    }

    init(account: AccountSignIn? = nil, shareCodes: (any ShareCodeStorage<HostShareCode>)? = nil,
         sleep: @escaping @MainActor (Duration) async throws -> Void) {
        self.account = account
        self.sleep = sleep
        self.shareCodes = shareCodes
        let kept = shareCodes?.load()
        keptShareCode = kept
        shareCode = HostShareCodeStatus(code: kept?.code)
        followAccount()
    }

    /// Asks the Go service for a new share code. The old one stops working at once: the controllers that added this
    /// host with it lose it and their sessions with it end, but stay connected (`shareCodeRevoked`).
    public func createShareCode() {
        guard shareCode.available, !shareCode.isCreating, connectionState == .connected, let connection else { return }
        shareCode.isCreating = true
        shareCode.failed = false
        Task {
            do {
                try await connection.send(SignalingMessage(.createShareCode))
            } catch {
                guard self.shareCode.isCreating else { return }
                self.shareCode.isCreating = false
                self.shareCode.failed = true
            }
        }
    }

    private func receiveShareCode(_ message: SignalingMessage) {
        switch message.payload {
        case let .shareCode(code, codeID):
            keep(HostShareCode(code: code, codeID: codeID))
            shareCode = HostShareCodeStatus(available: true, code: code)
        case let .shareCodeState(codeID, failed):
            // A code replaced elsewhere, or one that stopped working when the host signed in again, is forgotten.
            if let kept = keptShareCode, kept.codeID != codeID { keep(nil) }
            shareCode = HostShareCodeStatus(available: true, code: keptShareCode?.code, failed: failed)
        default:
            break
        }
    }

    private func keep(_ code: HostShareCode?) {
        keptShareCode = code
        if let code { shareCodes?.save(code) } else { shareCodes?.clear() }
    }

    /// Reconnects once a sign-in stores a new credential. Signing out or a rejected credential leaves
    /// the host offline instead.
    private func followAccount() {
        guard let account else { return }
        withObservationTracking {
            _ = account.state
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if let credential = self.account?.credential?.credential, credential != self.registeredCredential,
                   let last = self.lastConnect {
                    self.connect(engine: last.engine, name: last.name, installationID: last.installationID,
                                 makeConnection: last.makeConnection)
                }
                self.followAccount()
            }
        }
    }

    public nonisolated static func registration(name: String, installationID: String,
                                                deviceCredential: String? = nil) -> SignalingMessage {
        SignalingMessage(.registerHost(name: name, installationID: installationID),
                         sessionResume: SessionResume(), deviceCredential: deviceCredential, supportsShareCodes: true)
    }

    /// `nil` while signed in, or when there is nothing to explain about the account.
    public var signInNotice: HostSignInNotice? {
        guard account?.credential == nil, connectionState == .signedOut else { return nil }
        return .offline
    }

    public func connect(
        engine: HostSessionEngine, name: String, installationID: String,
        makeConnection: @escaping @MainActor () -> (any SignalingConnection)?
    ) {
        guard shutdownTask == nil else { return }
        lastConnect = (engine, name, installationID, makeConnection)
        registeredCredential = account?.credential?.credential
        let registration = Self.registration(name: name, installationID: installationID,
                                             deviceCredential: registeredCredential)
        // The Go service registers only signed-in devices (D-10, DKS-508): a host that is not signed in waits
        // for its sign-in, which connects it, instead of being refused (DKS-510).
        let waitsForSignIn = account != nil && registeredCredential == nil
        connectionState = waitsForSignIn ? .accountRequired : .connecting
        let previous = connectionTask
        previous?.cancel()
        connectionTask = Task {
            await previous?.value
            guard !Task.isCancelled, !waitsForSignIn else { return }
            await run(engine: engine, registration: registration, makeConnection: makeConnection)
        }
    }

    public func send(_ message: SignalingMessage) async throws {
        guard let connection else { throw CancellationError() }
        try await connection.send(message)
    }

    /// Signs the host out: forgets its device credential, ends the current session and disconnects.
    /// It stays offline until it signs in again and `connect` runs.
    public func signOut(engine: HostSessionEngine) async {
        guard shutdownTask == nil else { return }
        account?.signOut()
        registeredCredential = nil
        // The share code belongs to the credential, which signing out gives up: the Go service deletes it when the
        // final message says so, and revokes it from the controllers that use it (DKS-488). Right after a reconnect
        // the Go service has not said yet whether it offers share codes; a host that keeps a code sends it anyway,
        // since a Go service that predates share codes ignores the message (DKS-499).
        let deletesShareCode = shareCode.available || (connectionState == .connected && keptShareCode != nil)
        keep(nil)
        shareCode = HostShareCodeStatus()
        connectionState = .signedOut
        let task = connectionTask
        connectionTask = nil
        task?.cancel()
        await endSessionAndClose(engine.endForSignOut(), connection,
                                 finalMessage: deletesShareCode ? SignalingMessage(.deleteShareCode) : nil)
        await task?.value
        // A sign-in during the teardown already started a new connection; leave it alone.
        guard connectionTask == nil else { return }
        connection = nil
        connectionState = .signedOut
    }

    public func shutdown(engine: HostSessionEngine) async {
        if shutdownTask == nil {
            shutdownTask = Task { [connection] in
                await endSessionAndClose(engine.endForShutdown(), connection)
            }
        }
        await shutdownTask?.value
        connectionTask?.cancel()
    }

    /// Lets the session end reach the controller, then closes signaling; each step is bounded.
    private func endSessionAndClose(
        _ ending: Task<Void, Never>?, _ connection: (any SignalingConnection)?, finalMessage: SignalingMessage? = nil
    ) async {
        if let ending {
            await completeShutdownStep { await ending.value }
        }
        if let connection {
            await completeShutdownStep { await connection.close(with: .goingAway, finalMessage: finalMessage) }
        }
    }

    /// Waits out the one-second budget of a shutdown step; tests replace it to control when the budget ends.
    @ObservationIgnored var shutdownStepSleep: @MainActor (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }

    private func completeShutdownStep(_ action: @escaping @MainActor () async -> Void) async {
        // Quit still needs to proceed if the operation cannot respond to cancellation.
        let completion = AsyncStream.makeStream(of: Void.self)
        let work = Task {
            await action()
            completion.continuation.finish()
        }
        let deadline = Task {
            do { try await shutdownStepSleep(.seconds(1)) } catch { return }
            completion.continuation.finish()
        }
        var completed = completion.stream.makeAsyncIterator()
        _ = await completed.next()
        deadline.cancel()
        work.cancel()
    }

    private func run(engine: HostSessionEngine, registration: SignalingMessage,
                     makeConnection: () -> (any SignalingConnection)?) async {
        let clock = ContinuousClock()
        var delay = 1
        while !Task.isCancelled, shutdownTask == nil {
            guard let socket = makeConnection() else {
                connectionState = .unavailable(reason: Self.invalidAddressReason)
                return
            }
            connection = socket
            // Another Go service, or the same one after an upgrade or a rollback, says again what it offers.
            shareCode = HostShareCodeStatus(code: keptShareCode?.code)
            var registrationWrittenAt: ContinuousClock.Instant?
            var failureReason = GoServiceNetworkFailure.interrupted.reason
            var acknowledgement: Task<Void, Never>?
            defer { acknowledgement?.cancel() }
            do {
                try await engine.runSignaling(on: socket, registration: registration, didRegister: {
                    guard !Task.isCancelled, self.shutdownTask == nil else { return }
                    registrationWrittenAt = clock.now
                    self.connectionState = .connected
                    guard let credential = registration.deviceCredential else { return }
                    // Version-independent: 4bc9dac sends a host nothing after registering it (DKS-524).
                    acknowledgement = Task {
                        do { try await socket.ping() } catch { return }
                        guard !Task.isCancelled, self.connection === socket, self.shutdownTask == nil,
                              self.acceptedCredential != credential else { return }
                        self.acceptedCredential = credential
                    }
                }, shouldReceive: {
                    guard self.shutdownTask == nil else { return false }
                    delay = 1
                    return true
                }, receiveShareCode: { message in
                    guard self.connection === socket else { return }
                    self.receiveShareCode(message)
                })
            } catch let exit as SignalingExit {
                switch exit {
                case .deviceRemoved:
                    failureReason = "设备已被管理员移除"
                case .accessDenied where registration.deviceCredential != nil:
                    // A Go service that predates accounts ignores the credential and asks for the access key.
                    stopRetrying(.unavailable(reason: "Go 服务不支持账号登录，请升级 Go 服务"))
                    return
                case .accessDenied, .accountRequired, .credentialRejected where registration.deviceCredential == nil:
                    // Not signed in. A Go service that predates D-10 asks for the access key instead (4003), which
                    // this App no longer has, or refuses it for an installation that signed in before (4007). There
                    // is no credential to forget (a failed keychain read must not delete a valid one).
                    guard !Task.isCancelled, shutdownTask == nil else { return }
                    stopRetrying(.accountRequired)
                    onSignInRequired?()
                    return
                case .replaced:
                    stopRetrying(.unavailable(reason: "同一主机已从另一处连接"))
                    return
                case let .upgradeRequired(minimumAppVersion):
                    stopRetrying(.upgradeRequired(minimumAppVersion: minimumAppVersion))
                    return
                case .credentialRejected:
                    guard !Task.isCancelled, shutdownTask == nil else { return }
                    // Retrying with the same credential would be refused forever: sign in again instead.
                    // Forget only that credential; a sign-in may have replaced it meanwhile.
                    if let rejected = registration.deviceCredential, account?.credential?.credential == rejected {
                        account?.credentialRejected()
                    }
                    stopRetrying(.signedOut)
                    onSignInRequired?()
                    return
                }
            } catch {
                if !(error is CancellationError) {
                    // The window and the menu say the kind in Chinese (DKS-541); the system's own wording, in
                    // English with its error code, goes to the diagnostic log only.
                    let failure = GoServiceNetworkFailure(error)
                    failureReason = failure.reason
                    Self.logger.error("Cannot reach the Go service: \(failureReason, privacy: .public) (\(String(describing: error), privacy: .public))")
                }
            }
            connection = nil
            guard !Task.isCancelled, shutdownTask == nil else { return }
            connectionState = .reconnecting(reason: failureReason)
            // A registration write alone can precede an immediate server disconnect.
            if let registrationWrittenAt, registrationWrittenAt.duration(to: clock.now) >= .seconds(30) { delay = 1 }
            do {
                try await sleep(.seconds(delay))
            } catch {
                guard !Task.isCancelled, shutdownTask == nil else { return }
                connectionState = .unavailable(reason: failureReason)
                return
            }
            delay = min(delay * 2, 30)
        }
    }

    private func stopRetrying(_ state: HostGoServiceConnectionState) {
        connection = nil
        guard !Task.isCancelled, shutdownTask == nil else { return }
        connectionState = state
    }
}
