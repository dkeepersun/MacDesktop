import RemoteCore

public final class HostSignaling {
    private let makeConnection: @MainActor () -> (any SignalingConnection)?
    private let sleep: @MainActor (Duration) async throws -> Void
    @MainActor private var connection: (any SignalingConnection)?

    public init(makeConnection: @escaping @MainActor () -> (any SignalingConnection)?,
                sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.makeConnection = makeConnection
        self.sleep = sleep
    }

    @MainActor public func send(_ message: SignalingMessage) async throws {
        guard let connection else { throw CancellationError() }
        try await connection.send(message)
    }

    @MainActor public func run(engine: HostSessionEngine, name: String, installationID: String) async {
        var delay = 1
        while !Task.isCancelled, let socket = makeConnection() {
            connection = socket
            do {
                try await socket.run(registering: {
                    try await engine.register(name: name, installationID: installationID)
                    delay = 1
                }, receiving: engine.receive)
            } catch SignalingClose.registrationReplaced {
                connection = nil
                await engine.close()
                return
            } catch {
                // Both a failed registration and a dropped connection use the retry below.
            }
            connection = nil
            await engine.close(reason: Task.isCancelled ? .hostDisconnected : .networkInterrupted)
            guard !Task.isCancelled else { return }
            do { try await sleep(.seconds(delay)) } catch { return }
            delay = min(delay * 2, 30)
        }
    }

    public static func registration(name: String, installationID: String) -> SignalingMessage {
        SignalingMessage(.registerHost(name: name, installationID: installationID))
    }
}
