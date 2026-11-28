import Foundation
import Network
import RemoteCore
import Testing

@Test private func usesBuiltInServerAddressWhenThereIsNoOverride() throws {
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    #expect(ServerAddress.resolve(defaults: defaults, builtInAddress: "https://remote.example:9443") ==
            "https://remote.example:9443")
}

@Test private func usesDevelopmentOverrideBeforeBuiltInServerAddress() throws {
    let suiteName = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set("192.168.1.10:8080", forKey: "serverAddress")
    #expect(ServerAddress.override(defaults: defaults) == "192.168.1.10:8080")
    #expect(ServerAddress.resolve(defaults: defaults, builtInAddress: "https://remote.example:9443") ==
            "192.168.1.10:8080")
    ServerAddress.saveOverride(" https://new.example:9443 ", replacing: "192.168.1.10:8080", defaults: defaults)
    #expect(defaults.string(forKey: "serverAddress") == "https://new.example:9443")
    ServerAddress.saveOverride(" \n ", replacing: "https://new.example:9443", defaults: defaults)
    #expect(defaults.string(forKey: "serverAddress") == nil)
    #expect(ServerAddress.resolve(defaults: defaults, builtInAddress: "https://remote.example:9443") ==
            "https://remote.example:9443")
}

@Test private func savingOtherSettingsDoesNotPersistALaunchAddress() throws {
    let suiteName = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set("https://saved.example", forKey: "serverAddress")
    let launchAddress = "http://localhost:8080"
    ServerAddress.saveOverride(launchAddress, replacing: launchAddress, defaults: defaults)
    #expect(defaults.string(forKey: "serverAddress") == "https://saved.example")
}

@Test(.timeLimit(.minutes(1)))
@MainActor private func httpsServerAddressStartsTLSHandshake() async throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let ports = AsyncThrowingStream.makeStream(of: UInt16.self)
    let headers = AsyncThrowingStream.makeStream(of: Data.self)
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready: if let port = listener.port { ports.continuation.yield(port.rawValue) }
        case .failed(let error): ports.continuation.finish(throwing: error)
        default: break
        }
    }
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, error in
            if let data { headers.continuation.yield(data) }
            headers.continuation.finish(throwing: error)
            connection.cancel()
        }
    }
    listener.start(queue: .global())
    defer { listener.cancel() }

    var ready = ports.stream.makeAsyncIterator()
    let port = try #require(await ready.next())
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    let address = ServerAddress.resolve(defaults: defaults, builtInAddress: "https://127.0.0.1:\(port)")
    let socket = try #require(SignalingSocket(serverAddress: address))
    let run = Task {
        try await socket.run(registering: {
            try await socket.send(SignalingMessage(.registerHost(name: "mini", installationID: "h")))
        }, receiving: { _ in })
    }
    defer { run.cancel() }
    var received = headers.stream.makeAsyncIterator()
    let header = try await received.next()
    // TLS handshake record type and major version, as sent on the wire.
    #expect(header == Data([0x16, 0x03]))
}
