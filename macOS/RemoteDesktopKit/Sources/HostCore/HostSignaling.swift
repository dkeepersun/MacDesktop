import Foundation
import Observation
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

/// What the setup window says about the account while the host is not signed in.
public enum HostSignInNotice: Equatable, Sendable {
    /// Signed out, or its credential was refused: the host is offline until it signs in again.
    case offline
    /// The host has not signed in yet, so the Go service does not register it.
    case accountRequired
}

@MainActor @Observable public final class HostSignaling {
    public private(set) var connectionState = HostGoServiceConnectionState.connecting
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

    public convenience init(account: AccountSignIn? = nil) {
        self.init(account: account, sleep: { try await Task.sleep(for: $0) })
    }

    init(account: AccountSignIn? = nil, sleep: @escaping @MainActor (Duration) async throws -> Void) {
        self.account = account
        self.sleep = sleep
        followAccount()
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
                         sessionResume: SessionResume(), deviceCredential: deviceCredential)
    }

    /// `nil` while signed in, or when there is nothing to explain about the account.
    public var signInNotice: HostSignInNotice? {
        guard account?.credential == nil else { return nil }
        return switch connectionState {
        case .accountRequired: .accountRequired
        case .signedOut: .offline
        default: nil
        }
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
        connectionState = .connecting
        let previous = connectionTask
        previous?.cancel()
        connectionTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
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
        connectionState = .signedOut
        let task = connectionTask
        connectionTask = nil
        task?.cancel()
        await endSessionAndClose(engine.endForSignOut(), connection)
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
    private func endSessionAndClose(_ ending: Task<Void, Never>?, _ connection: (any SignalingConnection)?) async {
        if let ending {
            await completeShutdownStep { await ending.value }
        }
        if let connection {
            await completeShutdownStep { await connection.close(with: .goingAway) }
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
                connectionState = .unavailable(reason: "Go 服务地址无效")
                return
            }
            connection = socket
            var registrationWrittenAt: ContinuousClock.Instant?
            var failureReason = "连接已中断"
            do {
                try await engine.runSignaling(on: socket, registration: registration, didRegister: {
                    guard !Task.isCancelled, self.shutdownTask == nil else { return }
                    registrationWrittenAt = clock.now
                    self.connectionState = .connected
                }, shouldReceive: {
                    guard self.shutdownTask == nil else { return false }
                    delay = 1
                    return true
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
                if !(error is CancellationError) { failureReason = error.localizedDescription }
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
