import Foundation
import Network
import RemoteCore
import Testing

private func listenForSignaling(autoReplyPing: Bool) async throws
    -> (listener: NWListener, port: UInt16, connections: AsyncStream<NWConnection>) {
    let parameters = NWParameters.tcp
    let ws = NWProtocolWebSocket.Options()
    ws.autoReplyPing = autoReplyPing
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
    var ready = ports.stream.makeAsyncIterator()
    do {
        let port = try #require(await ready.next())
        return (listener, port, connections.stream)
    } catch {
        listener.cancel()
        throw error
    }
}

/// Only keeps a frame read that never completes from hanging the test; a loaded machine can delay each main-actor
/// receive and Network.framework callback by seconds, so the limit stays well inside the one-minute test limit.
private let signalingExchangeLimit: Duration = .seconds(30)

private enum SignalingSocketScenario: CaseIterable {
    case stalled, replaced, deviceRemoved, credentialRejected, goingAway, cancelled, aborted
}

@Test(.timeLimit(.minutes(1)), arguments: SignalingSocketScenario.allCases)
@MainActor private func signalingSocketHandlesHeartbeatAndClose(scenario: SignalingSocketScenario) async throws {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: false)
    defer { listener.cancel() }
    let serverCloses = scenario == .replaced || scenario == .deviceRemoved
    // Only `.stalled` leaves a ping unanswered. Elsewhere a loaded test process can take longer than a short timeout
    // to write the ping or handle the pong, and the timeout would end the connection the test expects (DKS-527).
    let pongTimeout: Duration = scenario == .stalled ? .seconds(1) : signalingExchangeLimit
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)",
                                              heartbeatInterval: serverCloses ? .seconds(15) : .milliseconds(200),
                                              pongTimeout: pongTimeout))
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
        try await Task.sleep(for: signalingExchangeLimit)
        Issue.record("Signaling did not finish the \(scenario) exchange before the test deadline")
        server.cancel()
    }
    defer { watchdog.cancel() }
    // Receiving a WebSocket message proves the handshake and registration succeeded.
    let (received, _) = await readFrame(from: server)
    let registration = try JSONDecoder().decode(SignalingMessage.self, from: #require(received))
    #expect(registration.kind == .registerHost)

    func readPastPings() async -> NWProtocolWebSocket.Metadata? {
        var frame: NWProtocolWebSocket.Metadata?
        repeat {
            (_, frame) = await readFrame(from: server)
        } while frame?.opcode == .ping
        return frame
    }

    switch scenario {
    case .stalled:
        let (_, ping) = await readFrame(from: server)
        try #require(ping?.opcode == .ping)
        await #expect(throws: (any Error).self) { try await run.value }
    case .replaced, .deviceRemoved, .credentialRejected:
        let close = NWProtocolWebSocket.Metadata(opcode: .close)
        let (code, expected): (UInt16, SignalingExit) = switch scenario {
        case .replaced: (4001, .replaced)
        case .credentialRejected: (4007, .credentialRejected)
        default: (4005, .deviceRemoved)
        }
        close.closeCode = .privateCode(code)
        let context = NWConnection.ContentContext(identifier: "server-close", metadata: [close])
        server.send(content: Data(), contentContext: context, isComplete: true, completion: .idempotent)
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
        // The 200 ms heartbeat keeps running while closing. Cancelling reaches the close frame through two more
        // main-actor jobs, and on a loaded Mac the next ping was written first. A ping before the close frame is
        // allowed, so the server skips it without answering; the heartbeat waits for that pong and sends no more.
        // The watchdog still ends a connection that never closes (DKS-591).
        let close = await readPastPings()
        #expect(close?.opcode == .close)
        #expect(close?.closeCode == .protocolCode(.goingAway))
        await closing.value
        _ = await run.result
    case .aborted:
        socket.abort()
        run.cancel()
        let frame = await readPastPings()
        #expect(frame == nil)
        await #expect(throws: (any Error).self) { try await run.value }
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
    let deliveries = AsyncStream.makeStream(of: Void.self)
    let run = Task {
        defer { deliveries.continuation.finish() }
        try await socket.run(registering: {
            try await socket.send(registration)
        }, receiving: { received.append($0); deliveries.continuation.yield() })
    }
    defer { run.cancel() }
    var accepted = connections.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    let watchdog = Task {
        try await Task.sleep(for: signalingExchangeLimit)
        Issue.record("Signaling did not finish the UTF-8 exchange for \(role) before the test deadline")
        server.cancel()
    }
    defer { watchdog.cancel() }

    let (registrationData, _) = await readFrame(from: server)
    #expect(try JSONDecoder().decode(SignalingMessage.self, from: #require(registrationData)) == registration)
    let fixtureStem = description.kind.rawValue
    func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: protocolFixtureRoot.appending(path: "signaling/\(name).json"))
    }
    try await sendFrame(fixture("\(fixtureStem)-utf8"), on: server)
    try await sendFrame(fixture("ice-candidate-utf8"), on: server)
    // When a frame fails the connection, Network.framework drops the messages it has read but not yet delivered. A
    // loaded machine often reads several frames at once, so the invalid frame waits until both messages arrived.
    var delivered = deliveries.stream.makeAsyncIterator()
    for _ in 0..<2 { _ = await delivered.next() }
    try await sendFrame(fixture("invalid-utf8/\(fixtureStem)"), on: server)

    // Network.framework can reject the text frame before JSON decoding.
    await #expect(throws: (any Error).self) { try await run.value }
    #expect(received == [description, candidate])
}

@MainActor private func startSignalingExchange(
    role: Device.Role, receive: @escaping @MainActor (SignalingMessage) -> Void
) async throws -> (run: Task<Void, any Error>, server: NWConnection, cleanup: () -> Void) {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: true)
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)"))
    let registration = role == .host
        ? SignalingMessage(.registerHost(name: "mini", installationID: "h"))
        : SignalingMessage(.registerController(name: "MacBook", installationID: "c"))
    let run = Task {
        try await socket.run(registering: { try await socket.send(registration) }, receiving: receive)
    }
    var accepted = connections.makeAsyncIterator()
    let server = try #require(await accepted.next())
    let watchdog = Task {
        try await Task.sleep(for: signalingExchangeLimit)
        Issue.record("Signaling did not finish the exchange for \(role) before the test deadline")
        server.cancel()
    }
    _ = await readFrame(from: server)
    return (run, server, {
        watchdog.cancel()
        run.cancel()
        server.cancel()
        listener.cancel()
    })
}

private func sendFrame(_ data: Data, opcode: NWProtocolWebSocket.Opcode = .text, closeCode: UInt16? = nil,
                       on server: NWConnection) async throws {
    let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
    if let closeCode { metadata.closeCode = .privateCode(closeCode) }
    let context = NWConnection.ContentContext(identifier: "server-frame", metadata: [metadata])
    try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, Error>) in
        server.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
            if let error { written.resume(throwing: error) }
            else { written.resume() }
        })
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [Device.Role.host, .controller])
@MainActor private func signalingSocketSkipsUnknownMessageTypesAndKeepsReceiving(role: Device.Role) async throws {
    var received: [SignalingMessage] = []
    let (run, server, cleanup) = try await startSignalingExchange(role: role) { received.append($0) }
    defer { cleanup() }

    let unknown = try Data(contentsOf: protocolFixtureRoot.appending(path: "signaling/unknown-type/host-status.json"))
    try await sendFrame(unknown, on: server)
    try await sendFrame(Data(#"{"type":"sessionEnded","sessionId":"session-1","reason":"hostScreenLocked"}"#.utf8),
                        on: server)
    try await sendFrame(Data(#"{"type":"sessionRejected","reason":"hostInMaintenance","retryAfter":30}"#.utf8),
                        on: server)
    try await sendFrame(Data(), opcode: .close, closeCode: 4001, on: server)

    await #expect(throws: SignalingExit.replaced) { try await run.value }
    #expect(received == [
        SignalingMessage(.sessionEnded(sessionID: "session-1", reason: .other)),
        SignalingMessage(.sessionRejected(reason: .other)),
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [
    ("请升级到 0.2 或更高版本", "0.2" as String?),
    ("请升级到 1.10.3-beta+45 或更高版本", "1.10.3-beta+45"),
    ("", nil),
    ("upgrade required", nil),
    ("请升级到 0.2\n请下载 或更高版本", nil),
    ("请升级到  或更高版本", nil),
])
@MainActor private func signalingSocketReportsUpgradeRequired(reason: String, minimumAppVersion: String?) async throws {
    let (run, server, cleanup) = try await startSignalingExchange(role: .host) { _ in }
    defer { cleanup() }
    try await sendFrame(Data(reason.utf8), opcode: .close, closeCode: 4006, on: server)
    await #expect(throws: SignalingExit.upgradeRequired(minimumAppVersion: minimumAppVersion)) { try await run.value }
}

/// Since D-10 the Go service closes a registration without a device credential with 4006 and the shared reason.
@Test(.timeLimit(.minutes(1)))
@MainActor private func signalingSocketReportsThatTheGoServiceRequiresAnAccount() async throws {
    let fixture = try String(contentsOf: protocolFixtureRoot.appending(path: "signaling/close-reasons/sign-in-required.txt"),
                             encoding: .utf8)
    let reason = fixture.trimmingCharacters(in: .whitespacesAndNewlines)
    let (run, server, cleanup) = try await startSignalingExchange(role: .host) { _ in }
    defer { cleanup() }
    try await sendFrame(Data(reason.utf8), opcode: .close, closeCode: 4006, on: server)
    await #expect(throws: SignalingExit.accountRequired) { try await run.value }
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

/// DKS-577: the Go service closes a malformed signaling message with 1008 and a registration it could not save with
/// 1011, each with an English close reason (`server/signaling.go`). Both Apps show the kind in Chinese, not
/// 「未知网络错误」; the close reason stays in the error for the diagnostic log.
@Test(.timeLimit(.minutes(1)), arguments: [
    (NWProtocolWebSocket.CloseCode.Defined.policyViolation, "invalid signaling message",
     GoServiceNetworkFailure.signalingRefused),
    (.policyViolation, "", .signalingRefused),
    (.internalServerError, "could not save device registration", .serviceError),
    (.internalServerError, "", .serviceError),
])
@MainActor private func signalingSocketSortsTheGoServicesOwnCloseCodes(
    code: NWProtocolWebSocket.CloseCode.Defined, reason: String, kind: GoServiceNetworkFailure
) async throws {
    let (run, server, cleanup) = try await startSignalingExchange(role: .host) { _ in }
    defer { cleanup() }
    let close = NWProtocolWebSocket.Metadata(opcode: .close)
    close.closeCode = .protocolCode(code)
    let context = NWConnection.ContentContext(identifier: "server-close", metadata: [close])
    server.send(content: Data(reason.utf8), contentContext: context, isComplete: true, completion: .idempotent)
    let error = try #require(await #expect(throws: (any Error).self) { try await run.value })
    let failure = GoServiceNetworkFailure(error)
    #expect(failure == kind)
    #expect(failure.goServiceSideExplanation != nil)
    if !reason.isEmpty { #expect(error.localizedDescription == reason, "the close reason is kept for the log") }
}
