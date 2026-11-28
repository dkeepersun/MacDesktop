import Foundation
import Network
import RemoteCore
import Testing

private func listenForSignaling(autoReplyPing: Bool, upgradesWebSocket: Bool = true) async throws
    -> (listener: NWListener, port: UInt16, connections: AsyncStream<NWConnection>) {
    let parameters = NWParameters.tcp
    if upgradesWebSocket {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = autoReplyPing
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    }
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
    var ready = ports.stream.makeAsyncIterator()
    do {
        let port = try #require(await ready.next())
        return (listener, port, connections.stream)
    } catch {
        listener.cancel()
        throw error
    }
}

private enum SignalingSocketScenario: CaseIterable {
    case stalled, replaced, accessDenied, goingAway, cancelled
}

@Test(.timeLimit(.minutes(1)))
@MainActor private func signalingSocketTimesOutWhenTheWebSocketUpgradeStalls() async throws {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: false, upgradesWebSocket: false)
    defer { listener.cancel() }
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)",
                                              heartbeatInterval: .milliseconds(200), pongTimeout: .milliseconds(200)))
    let finished = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
    let run = Task {
        defer { finished.continuation.yield(true) }
        try await socket.run(registering: { Issue.record("Registered before the WebSocket upgrade") }, receiving: { _ in })
    }
    defer { run.cancel() }
    var accepted = connections.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(2))
        finished.continuation.yield(false)
        socket.abort()
    }
    defer { watchdog.cancel() }
    var result = finished.stream.makeAsyncIterator()
    #expect(await result.next() == true)
    await #expect(throws: (any Error).self) { try await run.value }
}

@Test(.timeLimit(.minutes(1)), arguments: SignalingSocketScenario.allCases)
@MainActor private func signalingSocketHandlesHeartbeatAndClose(scenario: SignalingSocketScenario) async throws {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: false)
    defer { listener.cancel() }
    let serverCloses = scenario == .replaced || scenario == .accessDenied
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)",
                                              heartbeatInterval: serverCloses ? .seconds(15) : .milliseconds(200),
                                              pongTimeout: .milliseconds(200)))
    let run = Task {
        try await socket.run(registering: {
            try await socket.send(SignalingMessage(.registerHost(name: "mini", installationID: "h")))
        }, receiving: { _ in })
    }
    defer { run.cancel() }
    var accepted = connections.makeAsyncIterator()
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
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [Device.Role.host, .controller])
@MainActor private func signalingSocketDeliversValidUTF8AndRejectsInvalidUTF8(role: Device.Role) async throws {
    let registration: SignalingMessage
    let description: SignalingMessage
    switch role {
    case .host:
        registration = SignalingMessage(.registerHost(name: "mini", installationID: "h"))
        description = SignalingMessage(.answer(sessionID: "session-1", sdp: "v=0\r\ns=会话\r\n"))
    case .controller:
        registration = SignalingMessage(.registerController(name: "MacBook", installationID: "c"))
        description = SignalingMessage(.offer(sessionID: "session-1", sdp: "v=0\r\ns=共享显示器🖥�\r\n"))
    }
    let candidate = SignalingMessage(.iceCandidate(sessionID: "session-1", candidate: ICECandidate(
        candidate: "candidate:1 1 UDP 2122260223 192.0.2.1 55000 typ host", sdpMid: "画面", sdpMLineIndex: 0
    )))

    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: true)
    defer { listener.cancel() }
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)"))
    var received: [SignalingMessage] = []
    let run = Task {
        try await socket.run(registering: {
            try await socket.send(registration)
        }, receiving: { received.append($0) })
    }
    defer { run.cancel() }
    var accepted = connections.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(4))
        Issue.record("Signaling did not finish the UTF-8 exchange for \(role) before the test deadline")
        server.cancel()
    }
    defer { watchdog.cancel() }

    let (registrationData, _) = await readFrame(from: server)
    #expect(try JSONDecoder().decode(SignalingMessage.self, from: #require(registrationData)) == registration)
    let fixtureStem = description.kind.rawValue
    for name in ["\(fixtureStem)-utf8", "ice-candidate-utf8", "invalid-utf8/\(fixtureStem)"] {
        let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "signaling/\(name).json"))
        let text = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: name, metadata: [text])
        try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, Error>) in
            server.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { written.resume(throwing: error) }
                else { written.resume() }
            })
        }
    }

    // Network.framework can reject the text frame before JSON decoding.
    await #expect(throws: (any Error).self) { try await run.value }
    #expect(received == [description, candidate])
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
