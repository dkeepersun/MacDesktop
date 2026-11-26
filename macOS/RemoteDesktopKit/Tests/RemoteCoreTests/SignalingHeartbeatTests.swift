import Foundation
import Network
import RemoteCore
import Testing

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func signalingExitsWhenServerStallsOrReplacesInstallation(replaced: Bool) async throws {
    let parameters = NWParameters.tcp
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = false
    parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let ports = AsyncThrowingStream.makeStream(of: UInt16.self)
    let connections = AsyncStream.makeStream(of: NWConnection.self)
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready: if let port = listener.port { ports.continuation.yield(port.rawValue) }
        case .failed(let error): ports.continuation.finish(throwing: error)
        default: break
        }
    }
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        connections.continuation.yield(connection)
    }
    listener.start(queue: .global())
    defer { listener.cancel() }
    var ready = ports.stream.makeAsyncIterator()
    let port = try #require(await ready.next())
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)",
                                              heartbeatInterval: replaced ? .seconds(15) : .milliseconds(200),
                                              pongTimeout: .milliseconds(200)))
    let run = Task {
        try await socket.run(registering: {
            try await socket.send(SignalingMessage(.registerHost(name: "mini", installationID: "h")))
        }, receiving: { _ in })
    }
    defer { run.cancel() }
    var accepted = connections.stream.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    // Receiving a WebSocket message proves the handshake and registration succeeded.
    let received = await withCheckedContinuation { continuation in
        server.receiveMessage { data, _, _, _ in continuation.resume(returning: data) }
    }
    let registration = try JSONDecoder().decode(SignalingMessage.self, from: #require(received))
    #expect(registration.kind == .registerHost)
    if replaced {
        let close = NWProtocolWebSocket.Metadata(opcode: .close)
        close.closeCode = .privateCode(4001)
        let context = NWConnection.ContentContext(identifier: "replacement", metadata: [close])
        server.send(content: Data(), contentContext: context, isComplete: true, completion: .idempotent)
        await #expect(throws: SignalingExit.self) { try await run.value }
    } else {
        await #expect(throws: (any Error).self) { try await run.value }
    }
}
