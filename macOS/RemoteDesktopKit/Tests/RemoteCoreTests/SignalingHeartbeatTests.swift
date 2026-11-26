import Foundation
import Network
import RemoteCore
import Testing

private enum SignalingSocketScenario: CaseIterable {
    case stalled, replaced, accessDenied, goingAway, cancelled, duplicateKeys
}

@Test(.timeLimit(.minutes(1)), arguments: SignalingSocketScenario.allCases)
@MainActor private func signalingSocketHandlesHeartbeatAndClose(scenario: SignalingSocketScenario) async throws {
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
    let checksHeartbeat = scenario == .stalled || scenario == .goingAway || scenario == .cancelled
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)",
                                              heartbeatInterval: checksHeartbeat ? .milliseconds(200) : .seconds(15),
                                              pongTimeout: .milliseconds(200)))
    var receivedMessages: [SignalingMessage] = []
    let run = Task {
        try await socket.run(registering: {
            try await socket.send(SignalingMessage(.registerHost(name: "mini", installationID: "h")))
        }, receiving: { message in
            receivedMessages.append(message)
            try #require(receivedMessages.count == 1, "Unexpected second signaling message")
        })
    }
    defer { run.cancel() }
    var accepted = connections.stream.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(4))
        Issue.record("Signaling did not finish the \(scenario) exchange before the test deadline")
        server.cancel()
    }
    defer { watchdog.cancel() }
    // Receiving a WebSocket message proves the handshake and registration succeeded.
    let (received, _) = await readFrame(from: server)
    let registration = try JSONDecoder().decode(SignalingMessage.self, from: #require(received))
    #expect(registration.kind == .registerHost)
    switch scenario {
    case .stalled:
        let (_, ping) = await readFrame(from: server)
        try #require(ping?.opcode == .ping)
        await #expect(throws: (any Error).self) { try await run.value }
    case .replaced, .accessDenied:
        let close = NWProtocolWebSocket.Metadata(opcode: .close)
        close.closeCode = .privateCode(scenario == .replaced ? 4001 : 4003)
        let context = NWConnection.ContentContext(identifier: "server-close", metadata: [close])
        server.send(content: Data(), contentContext: context, isComplete: true, completion: .idempotent)
        let expected: SignalingExit = scenario == .replaced ? .replaced : .accessDenied
        await #expect(throws: expected) { try await run.value }
    case .goingAway, .cancelled:
        // A second ping demonstrates that the first pong kept the connection alive.
        for _ in 0..<2 {
            let (payload, ping) = await readFrame(from: server)
            try #require(ping?.opcode == .ping)
            let pong = NWProtocolWebSocket.Metadata(opcode: .pong)
            let context = NWConnection.ContentContext(identifier: "pong", metadata: [pong])
            server.send(content: payload, contentContext: context, isComplete: true, completion: .idempotent)
        }
        let closing = Task {
            if scenario == .cancelled { run.cancel() }
            else { await socket.close(with: .goingAway) }
        }
        let (_, close) = await readFrame(from: server)
        #expect(close?.opcode == .close)
        #expect(close?.closeCode == .protocolCode(.goingAway))
        await closing.value
        _ = await run.result
    case .duplicateKeys:
        let directory = fixtureRoot.appending(path: "signaling", directoryHint: .isDirectory)
        for name in ["with-extensions/answer.json", "duplicate-keys/answer-null-last.json"] {
            let data = try Data(contentsOf: directory.appending(path: name))
            let text = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "server-message", metadata: [text])
            server.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
        }
        await #expect(throws: DecodingError.self) { try await run.value }
        #expect(receivedMessages == [
            SignalingMessage(.answer(sessionID: "session-1", sdp: "v=0\r\na=x-extension:{\"candidate\":\"ice\"}\\path\r\n")),
        ])
    }
}

private func readFrame(from server: NWConnection) async -> (Data?, NWProtocolWebSocket.Metadata?) {
    await withCheckedContinuation { continuation in
        server.receiveMessage { data, context, _, _ in
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            continuation.resume(returning: (data, metadata))
        }
    }
}
