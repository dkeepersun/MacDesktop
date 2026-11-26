import RemoteCore

public enum HostSignaling {
    public static func registration(name: String, installationID: String) -> SignalingMessage {
        SignalingMessage(.registerHost(name: name, installationID: installationID))
    }
}

extension HostSignaling {
    @MainActor public static func run(
        name: String, installationID: String,
        makeConnection: () -> (any SignalingConnection)?,
        connected: (any SignalingConnection) -> HostSessionEngine,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        var delay = 1
        while !Task.isCancelled, let connection = makeConnection() {
            let engine = connected(connection)
            do {
                try await connection.run(registering: {
                    try await engine.register(name: name, installationID: installationID)
                }, receiving: engine.receive)
            } catch SignalingFailure.registrationReplaced {
                await engine.close()
                return
            } catch {
                // Transport failures use the same backoff as an unexpected EOF.
            }
            await engine.close()
            guard !Task.isCancelled else { return }
            do { try await sleep(.seconds(delay)) } catch { return }
            delay = min(delay * 2, 30)
        }
    }
}
