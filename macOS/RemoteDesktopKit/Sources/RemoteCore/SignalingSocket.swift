import Foundation
import Network
import Synchronization

public protocol SignalingConnection: AnyObject {
    @MainActor func send(_ message: SignalingMessage) async throws
    @MainActor func close(with code: NWProtocolWebSocket.CloseCode.Defined) async
    @MainActor func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void,
        didConfirmRegistration: (@MainActor () -> Void)?
    ) async throws
}

public extension SignalingConnection {
    @MainActor func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        try await run(registering: register, receiving: receive, didConfirmRegistration: nil)
    }
}

public enum SignalingExit: Error, Equatable { case replaced, accessDenied }

private enum SignalingFailure: LocalizedError {
    case closed(String)
    case registrationTimedOut
    case pongTimedOut

    var errorDescription: String? {
        switch self {
        case .closed(let reason): reason
        case .registrationTimedOut: "向 Go 服务登记超时"
        case .pongTimedOut: "等待 Go 服务心跳响应超时"
        }
    }
}

public final class SignalingSocket: SignalingConnection, Sendable {
    package enum HeartbeatSchedulingPoint: Sendable {
        case beforeSending
        case beforeProcessingPong
    }

    private static let replacedInstallationCode = NWProtocolWebSocket.CloseCode.privateCode(4001)
    private static let accessDeniedCode = NWProtocolWebSocket.CloseCode.privateCode(4003)
    private let socket: NWConnection
    private let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.signaling")
    private let heartbeatInterval: Duration
    private let pongTimeout: Duration
    private let delayHeartbeat: (@MainActor @Sendable (HeartbeatSchedulingPoint) async throws -> Void)?

    public convenience init?(serverAddress: String) {
        self.init(serverAddress: serverAddress, heartbeatInterval: .seconds(15), pongTimeout: .seconds(10))
    }

    package init?(
        serverAddress: String,
        heartbeatInterval: Duration,
        pongTimeout: Duration,
        delayHeartbeat: (@MainActor @Sendable (HeartbeatSchedulingPoint) async throws -> Void)? = nil
    ) {
        self.heartbeatInterval = heartbeatInterval
        self.pongTimeout = pongTimeout
        self.delayHeartbeat = delayHeartbeat
        let address = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = address.contains("://") ? address : "http://" + address
        guard var components = URLComponents(string: urlString), let host = components.host, !host.isEmpty
        else { return nil }

        let parameters: NWParameters
        switch components.scheme?.lowercased() {
        case "http", "ws":
            components.scheme = "ws"
            parameters = .tcp
        case "https", "wss":
            components.scheme = "wss"
            parameters = .tls
        default: return nil
        }
        components.path = "/ws"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }

        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        socket = NWConnection(to: .url(url), using: parameters)
    }

    public func send(_ message: SignalingMessage) async throws {
        try await send(JSONEncoder().encode(message), metadata: NWProtocolWebSocket.Metadata(opcode: .text))
    }

    public func close(with code: NWProtocolWebSocket.CloseCode.Defined) async {
        let frame = NWProtocolWebSocket.Metadata(opcode: .close)
        frame.closeCode = .protocolCode(code)
        let deadline = Task {
            try await Task.sleep(for: .seconds(1))
            socket.cancel()
        }
        defer {
            deadline.cancel()
            socket.cancel()
        }
        try? await send(Data(), metadata: frame)
    }

    @MainActor public func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void,
        didConfirmRegistration: (@MainActor () -> Void)?
    ) async throws {
        socket.start(queue: queue)
        try await withTaskCancellationHandler {
            let clock = ContinuousClock()
            let scheduledProbe = clock.now + heartbeatInterval
            let registrationTimeout = scheduledProbe + pongTimeout
            var timeout: SignalingFailure?
            let registrationDeadline = Task {
                try await clock.sleep(until: registrationTimeout)
                timeout = .registrationTimedOut
                socket.cancel()
            }
            defer {
                registrationDeadline.cancel()
                socket.cancel()
            }
            do {
                try await register()
                registrationDeadline.cancel()
                try Task.checkCancellation()
                if let timeout { throw timeout }
                var controllerRegisteredBeforeProbe = false
                let heartbeat = Task {
                    // The host probes right after writing registration to confirm it.
                    // The controller schedules its first probe from connection start.
                    let firstProbe = didConfirmRegistration == nil ? scheduledProbe : clock.now
                    try await monitorHeartbeat(
                        firstProbe: firstProbe,
                        controllerRegisteredBeforeProbe: { controllerRegisteredBeforeProbe },
                        confirmingRegistration: didConfirmRegistration
                    ) {
                        timeout = .pongTimedOut
                    }
                }
                defer { heartbeat.cancel() }
                while true {
                    if let data = try await receiveFrame() {
                        let message = try JSONDecoder().decode(SignalingMessage.self, from: data)
                        // The Go service sends the device list only after controller registration.
                        if didConfirmRegistration == nil, message.kind == .deviceList, clock.now <= scheduledProbe {
                            controllerRegisteredBeforeProbe = true
                        }
                        try await receive(message)
                    }
                }
            } catch {
                try Task.checkCancellation()
                if let timeout { throw timeout }
                throw error
            }
        } onCancel: {
            Task { await close(with: .goingAway) }
        }
    }

    private func receiveFrame() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            socket.receiveMessage { data, context, _, error in
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
                if let metadata, metadata.opcode == .close {
                    if metadata.closeCode == Self.replacedInstallationCode {
                        continuation.resume(throwing: SignalingExit.replaced)
                    } else if metadata.closeCode == Self.accessDeniedCode {
                        continuation.resume(throwing: SignalingExit.accessDenied)
                    } else if let data, let reason = String(data: data, encoding: .utf8), !reason.isEmpty {
                        continuation.resume(throwing: SignalingFailure.closed(reason))
                    } else if metadata.closeCode == .protocolCode(.internalServerError) {
                        continuation.resume(throwing: SignalingFailure.closed("Go 服务内部错误"))
                    } else {
                        continuation.resume(throwing: CancellationError())
                    }
                } else if let error {
                    continuation.resume(throwing: error)
                } else if metadata?.opcode == .text || metadata?.opcode == .binary, let data {
                    continuation.resume(returning: data)
                } else if context == nil {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    @MainActor private func send(_ data: Data, metadata: NWProtocolWebSocket.Metadata) async throws {
        let context = NWConnection.ContentContext(identifier: "signaling", metadata: [metadata])
        try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, Error>) in
            socket.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { written.resume(throwing: error) }
                else { written.resume() }
            })
        }
    }

    @MainActor private func monitorHeartbeat(
        firstProbe: ContinuousClock.Instant,
        controllerRegisteredBeforeProbe: @MainActor () -> Bool,
        confirmingRegistration didConfirmRegistration: (@MainActor () -> Void)?,
        onTimeout: @escaping @MainActor () -> Void
    ) async throws {
        let clock = ContinuousClock()
        var probeAt = firstProbe
        var firstPongDeadline: ContinuousClock.Instant? = firstProbe + pongTimeout
        var confirm = didConfirmRegistration
        while !Task.isCancelled {
            try await clock.sleep(until: probeAt)
            try await delayHeartbeat?(.beforeSending)
            let pong = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
            let ping = NWProtocolWebSocket.Metadata(opcode: .ping)
            // Keep the initial budget while probing for registration. Once registered,
            // a Ping gets its full reply window when sent.
            let waitUntil: ContinuousClock.Instant
            if let firstPongDeadline, !controllerRegisteredBeforeProbe() {
                waitUntil = firstPongDeadline
            } else {
                waitUntil = clock.now + pongTimeout
            }
            let pongArrivedInTime = Mutex(false)
            ping.setPongHandler(queue) { error in
                if error == nil {
                    // Record arrival on the network queue before the main actor consumes the Pong.
                    let timely = pongArrivedInTime.withLock { arrived in
                        arrived = clock.now <= waitUntil
                        return arrived
                    }
                    guard timely else { return }
                }
                pong.continuation.yield(error == nil)
                pong.continuation.finish()
            }
            let deadline = Task {
                try await clock.sleep(until: waitUntil)
                guard !Task.isCancelled, !pongArrivedInTime.withLock({ $0 }) else { return }
                onTimeout()
                socket.cancel()
            }
            defer { deadline.cancel() }
            do {
                try await send(Data(), metadata: ping)
                try await delayHeartbeat?(.beforeProcessingPong)
                var replies = pong.stream.makeAsyncIterator()
                if await replies.next() == true {
                    if !Task.isCancelled { confirm?() }
                    confirm = nil
                    firstPongDeadline = nil
                    probeAt = clock.now + heartbeatInterval
                    continue
                }
            } catch {
                // The connection may already have failed while writing the ping.
            }
            if !Task.isCancelled { socket.cancel() }
            return
        }
    }
}
