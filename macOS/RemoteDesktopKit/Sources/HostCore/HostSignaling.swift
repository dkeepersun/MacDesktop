import RemoteCore

@MainActor public final class HostSignaling {
    private var connection: (any SignalingConnection)?

    public init() {}

    public nonisolated static func registration(name: String, installationID: String) -> SignalingMessage {
        SignalingMessage(.registerHost(name: name, installationID: installationID))
    }

    public func send(_ message: SignalingMessage) async throws {
        guard let connection else { throw CancellationError() }
        try await connection.send(message)
    }

    public func run(engine: HostSessionEngine, registration: SignalingMessage,
                    makeConnection: () -> (any SignalingConnection)?,
                    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        let clock = ContinuousClock()
        var delay = 1
        while !Task.isCancelled, let socket = makeConnection() {
            connection = socket
            var registeredAt: ContinuousClock.Instant?
            do {
                try await socket.run(registering: {
                    try await socket.send(registration)
                    registeredAt = clock.now
                }, receiving: { message in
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
            // A registration write alone can precede an immediate server disconnect.
            if let registeredAt, registeredAt.duration(to: clock.now) >= .seconds(30) { delay = 1 }
            engine.signalingDisconnected()
            guard !Task.isCancelled else { return }
            do { try await sleep(.seconds(delay)) } catch { return }
            delay = min(delay * 2, 30)
        }
    }
}
