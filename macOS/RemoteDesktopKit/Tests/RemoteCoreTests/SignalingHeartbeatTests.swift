import Foundation
import Network
import RemoteCore
import Testing

private func listenForSignaling(autoReplyPing: Bool?) async throws
    -> (listener: NWListener, port: UInt16, connections: AsyncStream<NWConnection>) {
    let parameters = NWParameters.tcp
    if let autoReplyPing {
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
    case registrationConfirmed, stalled, registrationRejected, replaced, accessDenied, goingAway, cancelled
}

@Test(.timeLimit(.minutes(1)), arguments: SignalingSocketScenario.allCases)
@MainActor private func signalingSocketHandlesHeartbeatAndClose(scenario: SignalingSocketScenario) async throws {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: false)
    defer { listener.cancel() }
    let verifyRegistration = [.registrationConfirmed, .registrationRejected, .replaced, .accessDenied].contains(scenario)
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)",
                                              heartbeatInterval: verifyRegistration ? .seconds(15) : .milliseconds(200),
                                              pongTimeout: verifyRegistration ? .seconds(4) : .milliseconds(200)))
    let confirmations = AsyncStream.makeStream(of: Void.self)
    var confirmed = false
    let confirmRegistration: (@MainActor () -> Void)?
    if verifyRegistration {
        confirmRegistration = {
            confirmed = true
            confirmations.continuation.yield()
        }
    } else {
        confirmRegistration = nil
    }
    let run = Task<Void, Error> {
        defer { confirmations.continuation.finish() }
        try await socket.run(registering: {
            try await socket.send(SignalingMessage(.registerHost(name: "mini", installationID: "h")))
        }, receiving: { _ in }, didConfirmRegistration: confirmRegistration)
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
    // Receiving the frame proves the handshake completed and the registration reached the service.
    let (received, _) = await readFrame(from: server)
    let registration = try JSONDecoder().decode(SignalingMessage.self, from: #require(received))
    #expect(registration.kind == .registerHost)
    switch scenario {
    case .registrationConfirmed:
        let (payload, ping) = await readFrame(from: server)
        try #require(ping?.opcode == .ping)
        #expect(!confirmed)
        let pong = NWProtocolWebSocket.Metadata(opcode: .pong)
        let context = NWConnection.ContentContext(identifier: "registration-probe", metadata: [pong])
        server.send(content: payload, contentContext: context, isComplete: true, completion: .idempotent)
        var events = confirmations.stream.makeAsyncIterator()
        try #require(await events.next() != nil)
        await socket.close(with: .goingAway)
        _ = await run.result
    case .stalled:
        let (_, ping) = await readFrame(from: server)
        try #require(ping?.opcode == .ping)
        let error = try #require(runError(await run.result))
        #expect(error.localizedDescription == "等待 Go 服务心跳响应超时")
    case .registrationRejected:
        let close = NWProtocolWebSocket.Metadata(opcode: .close)
        close.closeCode = .protocolCode(.internalServerError)
        let context = NWConnection.ContentContext(identifier: "registration-rejected", metadata: [close])
        server.send(content: Data("could not save device registration".utf8),
                    contentContext: context, isComplete: true, completion: .idempotent)
        let error = try #require(runError(await run.result))
        #expect(error.localizedDescription == "could not save device registration")
        #expect(!confirmed)
    case .replaced, .accessDenied:
        let (_, ping) = await readFrame(from: server)
        try #require(ping?.opcode == .ping)
        let close = NWProtocolWebSocket.Metadata(opcode: .close)
        close.closeCode = .privateCode(scenario == .replaced ? 4001 : 4003)
        let context = NWConnection.ContentContext(identifier: "server-close", metadata: [close])
        server.send(content: Data(), contentContext: context, isComplete: true, completion: .idempotent)
        let expected: SignalingExit = scenario == .replaced ? .replaced : .accessDenied
        await #expect(throws: expected) { try await run.value }
        #expect(!confirmed)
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

@Test(.timeLimit(.minutes(1)), arguments: [SignalingSocket.HeartbeatSchedulingPoint.beforeSending, .beforeProcessingPong])
@MainActor private func signalingStaysConnectedWhenARegularHeartbeatIsDelayed(
    at delayedPoint: SignalingSocket.HeartbeatSchedulingPoint
) async throws {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: false)
    defer { listener.cancel() }
    var delayNextProbe = false
    let configuredSocket = SignalingSocket(
        serverAddress: "127.0.0.1:\(port)",
        heartbeatInterval: .milliseconds(200),
        pongTimeout: .seconds(1),
        delayHeartbeat: { point in
            if point == delayedPoint, delayNextProbe {
                delayNextProbe = false
                // Delay only this connection past the deadline, leaving the peer and other tests running.
                try await Task.sleep(for: .seconds(1.5))
            }
        }
    )
    let socket = try #require(configuredSocket)
    let offer = SignalingMessage(.offer(sessionID: "session-1", sdp: "offer"))
    let answer = SignalingMessage(.answer(sessionID: "session-1", sdp: "answer"))
    let run = Task {
        try await socket.run(registering: {
            try await socket.send(SignalingMessage(.registerHost(name: "mini", installationID: "h")))
        }, receiving: { message in
            try #require(message == offer)
            try await socket.send(answer)
        }, didConfirmRegistration: {
            delayNextProbe = true
        })
    }
    defer { run.cancel() }
    var accepted = connections.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(8))
        Issue.record("Signaling did not finish the exchange after a delayed heartbeat")
        server.cancel()
    }
    defer { watchdog.cancel() }

    let (_, registration) = await readFrame(from: server)
    try #require(registration?.opcode == .text)
    // The third Ping proves the delayed second Ping's Pong was accepted.
    for probe in 1...3 {
        let (payload, ping) = await readFrame(from: server)
        try #require(ping?.opcode == .ping, "Expected Ping \(probe)")
        if probe == 2 { try await Task.sleep(for: .milliseconds(100)) }
        let pong = NWProtocolWebSocket.Metadata(opcode: .pong)
        let context = NWConnection.ContentContext(identifier: "pong", metadata: [pong])
        server.send(content: payload, contentContext: context, isComplete: true, completion: .idempotent)
    }

    let text = NWProtocolWebSocket.Metadata(opcode: .text)
    let context = NWConnection.ContentContext(identifier: "offer", metadata: [text])
    server.send(content: try JSONEncoder().encode(offer), contentContext: context,
                isComplete: true, completion: .idempotent)
    let (data, _) = await readFrame(from: server)
    #expect(try JSONDecoder().decode(SignalingMessage.self, from: #require(data)) == answer)
    await socket.close(with: .goingAway)
    _ = await run.result
}

@Test(.timeLimit(.minutes(1)))
@MainActor private func controllerStaysConnectedWhenFirstHeartbeatIsDelayedAfterRegistration() async throws {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: false)
    defer { listener.cancel() }
    var receivedDeviceList = false
    var delayFirstProbe = true
    let configuredSocket = SignalingSocket(
        serverAddress: "127.0.0.1:\(port)",
        heartbeatInterval: .seconds(1.5),
        pongTimeout: .seconds(1),
        delayHeartbeat: { point in
            if point == .beforeSending, delayFirstProbe {
                delayFirstProbe = false
                try #require(receivedDeviceList)
                // The first Ping is due now. Hold it past the old Pong deadline.
                try await Task.sleep(for: .seconds(1.5))
            }
        }
    )
    let socket = try #require(configuredSocket)
    let registration = SignalingMessage(.registerController(name: "MacBook", installationID: "c"))
    let deviceList = SignalingMessage(.deviceList([
        Device(role: .controller, name: "MacBook", installationID: "c", online: true),
        Device(role: .host, name: "mini", installationID: "h", online: true),
    ]))
    let offer = SignalingMessage(.offer(sessionID: "session-1", sdp: "offer"))
    let answer = SignalingMessage(.answer(sessionID: "session-1", sdp: "answer"))
    let run = Task {
        try await socket.run(registering: {
            try await socket.send(registration)
        }, receiving: { message in
            if message == deviceList {
                receivedDeviceList = true
            } else {
                try #require(message == offer)
                try await socket.send(answer)
            }
        })
    }
    defer { run.cancel() }
    var accepted = connections.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(8))
        Issue.record("Controller did not finish the exchange after a delayed first heartbeat")
        server.cancel()
    }
    defer { watchdog.cancel() }

    let (registrationData, _) = await readFrame(from: server)
    #expect(try JSONDecoder().decode(SignalingMessage.self, from: #require(registrationData)) == registration)
    let text = NWProtocolWebSocket.Metadata(opcode: .text)
    let listContext = NWConnection.ContentContext(identifier: "device-list", metadata: [text])
    server.send(content: try JSONEncoder().encode(deviceList), contentContext: listContext,
                isComplete: true, completion: .idempotent)
    // A second Ping proves the delayed first Ping's Pong was accepted.
    for probe in 1...2 {
        let (payload, ping) = await readFrame(from: server)
        try #require(ping?.opcode == .ping, "Expected controller Ping \(probe)")
        if probe == 1 { try await Task.sleep(for: .milliseconds(100)) }
        let pong = NWProtocolWebSocket.Metadata(opcode: .pong)
        let context = NWConnection.ContentContext(identifier: "pong", metadata: [pong])
        server.send(content: payload, contentContext: context, isComplete: true, completion: .idempotent)
    }

    let offerContext = NWConnection.ContentContext(identifier: "offer", metadata: [text])
    server.send(content: try JSONEncoder().encode(offer), contentContext: offerContext,
                isComplete: true, completion: .idempotent)
    let (data, _) = await readFrame(from: server)
    #expect(try JSONDecoder().decode(SignalingMessage.self, from: #require(data)) == answer)
    await socket.close(with: .goingAway)
    _ = await run.result
}

@Test(.timeLimit(.minutes(1)))
@MainActor private func signalingReportsRegistrationTimeoutWhenHandshakeStalls() async throws {
    // Accept TCP without answering the WebSocket handshake.
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: nil)
    defer { listener.cancel() }
    let socket = try #require(SignalingSocket(serverAddress: "127.0.0.1:\(port)",
                                              heartbeatInterval: .milliseconds(400), pongTimeout: .milliseconds(400)))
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
        Issue.record("Registration did not time out")
        server.cancel()
    }
    defer { watchdog.cancel() }

    let error = try #require(runError(await run.result))
    #expect(error.localizedDescription == "向 Go 服务登记超时")
}

@Test(.timeLimit(.minutes(1)))
@MainActor private func controllerKeepsFirstHeartbeatDeadlineAfterSlowRegistration() async throws {
    let (listener, port, connections) = try await listenForSignaling(autoReplyPing: false)
    defer { listener.cancel() }
    let deviceList = SignalingMessage(.deviceList([
        Device(role: .controller, name: "MacBook", installationID: "c", online: true),
    ]))
    let registrationConfirmed = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let configuredSocket = SignalingSocket(
        serverAddress: "127.0.0.1:\(port)",
        heartbeatInterval: .seconds(1),
        pongTimeout: .seconds(3),
        delayHeartbeat: { point in
            if point == .beforeSending {
                var confirmations = registrationConfirmed.stream.makeAsyncIterator()
                try #require(await confirmations.next() != nil)
            }
        }
    )
    let socket = try #require(configuredSocket)
    let started = ContinuousClock.now
    let run = Task {
        try await socket.run(registering: {
            try await Task.sleep(for: .seconds(2.5))
            try await socket.send(SignalingMessage(.registerController(name: "MacBook", installationID: "c")))
        }, receiving: { message in
            try #require(message == deviceList)
            registrationConfirmed.continuation.yield()
        })
    }
    defer { run.cancel() }
    var accepted = connections.makeAsyncIterator()
    let server = try #require(await accepted.next())
    defer { server.cancel() }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(8))
        Issue.record("Controller heartbeat did not time out")
        server.cancel()
    }
    defer { watchdog.cancel() }

    let (registration, _) = await readFrame(from: server)
    #expect(try JSONDecoder().decode(SignalingMessage.self, from: #require(registration)).kind == .registerController)
    let text = NWProtocolWebSocket.Metadata(opcode: .text)
    let context = NWConnection.ContentContext(identifier: "device-list", metadata: [text])
    server.send(content: try JSONEncoder().encode(deviceList), contentContext: context,
                isComplete: true, completion: .idempotent)
    let (_, probe) = await readFrame(from: server)
    try #require(probe?.opcode == .ping)
    let error = try #require(runError(await run.result))
    #expect(error.localizedDescription == "等待 Go 服务心跳响应超时")
    // The original budget is four seconds. A fresh window at the late Ping takes at least 5.5 seconds.
    #expect(started.duration(to: .now) < .seconds(4.9))
}

private func runError(_ result: Result<Void, any Error>) -> (any Error)? {
    if case .failure(let error) = result { return error }
    return nil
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
