import RemoteCore

@MainActor public final class HostSignaling {
    private var connection: (any SignalingConnection)?
    private var shutdownTask: Task<Void, Never>?

    public init() {}

    public nonisolated static func registration(name: String, installationID: String) -> SignalingMessage {
        SignalingMessage(.registerHost(name: name, installationID: installationID))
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

    public func run(engine: HostSessionEngine, registration: SignalingMessage,
                    makeConnection: () -> (any SignalingConnection)?,
                    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        let clock = ContinuousClock()
        var delay = 1
        while !Task.isCancelled, shutdownTask == nil, let socket = makeConnection() {
            connection = socket
            var registeredAt: ContinuousClock.Instant?
            do {
                try await socket.run(registering: {
                    try await socket.send(registration)
                    registeredAt = clock.now
                }, receiving: { message in
                    guard shutdownTask == nil else { return }
                    delay = 1
                    try await engine.receive(message)
                })
            } catch SignalingExit.replaced {
                connection = nil
                engine.signalingDisconnected()
                return
            } catch {
                // A failed attempt or a lost connection enters the same backoff.
            }
            connection = nil
            guard shutdownTask == nil else { return }
            // A registration write alone can precede an immediate server disconnect.
            if let registeredAt, registeredAt.duration(to: clock.now) >= .seconds(30) { delay = 1 }
            engine.signalingDisconnected()
            guard !Task.isCancelled else { return }
            do { try await sleep(.seconds(delay)) } catch { return }
            delay = min(delay * 2, 30)
        }
    }
}
