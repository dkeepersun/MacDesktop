import Foundation
import Network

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

public final class SignalingSocket: SignalingConnection, Sendable {
    private static let replacedInstallationCode = NWProtocolWebSocket.CloseCode.privateCode(4001)
    private static let accessDeniedCode = NWProtocolWebSocket.CloseCode.privateCode(4003)
    private let socket: NWConnection
    private let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.signaling")
    private let heartbeatInterval: Duration
    private let pongTimeout: Duration

    public convenience init?(serverAddress: String) {
        self.init(serverAddress: serverAddress, heartbeatInterval: .seconds(15), pongTimeout: .seconds(10))
    }

    package init?(serverAddress: String, heartbeatInterval: Duration, pongTimeout: Duration) {
        self.heartbeatInterval = heartbeatInterval
        self.pongTimeout = pongTimeout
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
            let registrationDeadline = Task {
                try await Task.sleep(for: heartbeatInterval + pongTimeout)
                socket.cancel()
            }
            defer {
                registrationDeadline.cancel()
                socket.cancel()
            }
            try await register()
            registrationDeadline.cancel()
            let heartbeat = Task {
                try await monitorHeartbeat(confirmingRegistration: didConfirmRegistration)
            }
            defer { heartbeat.cancel() }
            while true {
                if let data = try await receiveFrame() {
                    try await receive(JSONDecoder().decode(SignalingMessage.self, from: data))
                }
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
                if metadata?.opcode == .close {
                    if metadata?.closeCode == Self.replacedInstallationCode {
                        continuation.resume(throwing: SignalingExit.replaced)
                    } else if metadata?.closeCode == Self.accessDeniedCode {
                        continuation.resume(throwing: SignalingExit.accessDenied)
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

    private func send(_ data: Data, metadata: NWProtocolWebSocket.Metadata) async throws {
        let context = NWConnection.ContentContext(identifier: "signaling", metadata: [metadata])
        try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, Error>) in
            socket.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error { written.resume(throwing: error) }
                else { written.resume() }
            })
        }
    }

    @MainActor private func monitorHeartbeat(confirmingRegistration didConfirmRegistration: (@MainActor () -> Void)?) async throws {
        var confirm = didConfirmRegistration
        while !Task.isCancelled {
            // The Go service reads the probe after processing the preceding registration frame.
            if confirm == nil { try await Task.sleep(for: heartbeatInterval) }
            let pong = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
            let ping = NWProtocolWebSocket.Metadata(opcode: .ping)
            ping.setPongHandler(queue) { error in
                pong.continuation.yield(error == nil)
                pong.continuation.finish()
            }
            let deadline = Task {
                try await Task.sleep(for: pongTimeout)
                socket.cancel()
            }
            defer { deadline.cancel() }
            do {
                try await send(Data(), metadata: ping)
                var replies = pong.stream.makeAsyncIterator()
                if await replies.next() == true {
                    if !Task.isCancelled { confirm?() }
                    confirm = nil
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
