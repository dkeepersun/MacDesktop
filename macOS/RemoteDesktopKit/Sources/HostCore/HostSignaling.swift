import Foundation
import Observation
import RemoteCore

public enum HostGoServiceConnectionState: Equatable {
    case connecting, connected
    case reconnecting(reason: String), unavailable(reason: String)
    case accessDenied
    case upgradeRequired(minimumAppVersion: String?)

    static let invalidAccessKey = "访问密钥无效"
}

@MainActor @Observable public final class HostSignaling {
    public private(set) var connectionState = HostGoServiceConnectionState.connecting
    public var accessKeyError: String? {
        connectionState == .accessDenied ? HostGoServiceConnectionState.invalidAccessKey : nil
    }
    @ObservationIgnored public private(set) lazy var accessKey = loadAccessKey()
    private let loadAccessKey: () -> String
    private let persistAccessKey: (String) -> Bool
    private let sleep: @MainActor (Duration) async throws -> Void
    private var connection: (any SignalingConnection)?
    private var connectionTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?

    public convenience init() {
        let store = AccessKeyStore(for: .host)
        self.init(loadAccessKey: store.load, persistAccessKey: store.save)
    }

    init(
        loadAccessKey: @escaping () -> String, persistAccessKey: @escaping (String) -> Bool,
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.loadAccessKey = loadAccessKey
        self.persistAccessKey = persistAccessKey
        self.sleep = sleep
    }

    public nonisolated static func registration(
        name: String, installationID: String, accessKey: String? = nil
    ) -> SignalingMessage {
        SignalingMessage(.registerHost(name: name, installationID: installationID, accessKey: accessKey),
                         sessionResume: SessionResume())
    }

    public func saveAccessKey(_ newKey: String, reconnect: () -> Void) -> Bool {
        let changed = !accessKey.utf8.elementsEqual(newKey.utf8)
        if changed {
            guard persistAccessKey(newKey) else { return false }
            accessKey = newKey
        }
        if changed || accessKeyError != nil {
            reconnect()
        }
        return true
    }

    public func connect(
        engine: HostSessionEngine, name: String, installationID: String,
        makeConnection: @escaping @MainActor () -> (any SignalingConnection)?
    ) {
        guard shutdownTask == nil else { return }
        let registration = Self.registration(
            name: name, installationID: installationID, accessKey: accessKey.isEmpty ? nil : accessKey
        )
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

    public func shutdown(engine: HostSessionEngine) async {
        if shutdownTask == nil {
            shutdownTask = Task { [connection] in
                if let ending = engine.endForShutdown() {
                    await completeShutdownStep { await ending.value }
                }
                if let connection {
                    await completeShutdownStep { await connection.close(with: .goingAway) }
                }
            }
        }
        await shutdownTask?.value
        connectionTask?.cancel()
    }

    private func completeShutdownStep(_ action: @escaping @MainActor () async -> Void) async {
        // Quit still needs to proceed if the operation cannot respond to cancellation.
        let completion = AsyncStream.makeStream(of: Void.self)
        let work = Task {
            await action()
            completion.continuation.finish()
        }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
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
                    failureReason = "设备已被机主移除"
                case .accessDenied:
                    stopRetrying(.accessDenied)
                    return
                case .replaced:
                    stopRetrying(.unavailable(reason: "同一主机已从另一处连接"))
                    return
                case let .upgradeRequired(minimumAppVersion):
                    stopRetrying(.upgradeRequired(minimumAppVersion: minimumAppVersion))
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
