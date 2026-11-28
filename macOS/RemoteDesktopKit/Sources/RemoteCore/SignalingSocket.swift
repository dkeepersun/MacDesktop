import Foundation
import Network

public protocol SignalingConnection: AnyObject {
    @MainActor func send(_ message: SignalingMessage) async throws
    /// Queue the final message before the close frame, then wait up to one second for the close reply.
    @MainActor func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async
    @MainActor func abort()
    @MainActor func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws
}

public extension SignalingConnection {
    @MainActor func close(with code: NWProtocolWebSocket.CloseCode.Defined) async {
        await close(with: code, finalMessage: nil)
    }
}

public enum SignalingExit: Error, Equatable { case replaced, accessDenied, deviceRemoved }

package struct SignalingCloseError: LocalizedError {
    let reason: String
    package let code: NWProtocolWebSocket.CloseCode
    package var errorDescription: String? { reason }
}

public final class SignalingSocket: SignalingConnection, Sendable {
    private static let replacedInstallationCode = NWProtocolWebSocket.CloseCode.privateCode(4001)
    private static let accessDeniedCode = NWProtocolWebSocket.CloseCode.privateCode(4003)
    private static let deviceRemovedCode = NWProtocolWebSocket.CloseCode.privateCode(4005)
    private let socket: NWConnection
    private let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.signaling")
    private let heartbeatInterval: Duration
    private let pongTimeout: Duration
    private let closeReplies = AsyncStream.makeStream(
        of: NWProtocolWebSocket.CloseCode.self, bufferingPolicy: .bufferingNewest(1)
    )
    @MainActor private var closeTask: Task<Void, Never>?

    public convenience init?(serverAddress: String) {
        self.init(serverAddress: serverAddress, heartbeatInterval: .seconds(15), pongTimeout: .seconds(10))
    }

    package init?(serverAddress: String, heartbeatInterval: Duration, pongTimeout: Duration) {
        self.heartbeatInterval = heartbeatInterval
        self.pongTimeout = pongTimeout
        guard let url = ServerAddress.webSocketURL(for: serverAddress) else { return nil }
        let parameters: NWParameters = url.scheme == "wss" ? .tls : .tcp

        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        socket = NWConnection(to: .url(url), using: parameters)
    }

    public func send(_ message: SignalingMessage) async throws {
        try await send(JSONEncoder().encode(message), metadata: NWProtocolWebSocket.Metadata(opcode: .text))
    }

    public func close(with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?) async {
        if closeTask == nil {
            closeTask = Task { await finishClose(with: code, finalMessage: finalMessage) }
        }
        await closeTask?.value
    }

    @MainActor private func finishClose(
        with code: NWProtocolWebSocket.CloseCode.Defined, finalMessage: SignalingMessage?
    ) async {
        let frame = NWProtocolWebSocket.Metadata(opcode: .close)
        let expectedReply = NWProtocolWebSocket.CloseCode.protocolCode(code)
        frame.closeCode = expectedReply
        // ControllerSessionEngine.discardConnection separately bounds waiting for its reader to exit.
        let deadline = Task {
            try await Task.sleep(for: .seconds(1))
            abort()
        }
        defer {
            deadline.cancel()
            abort()
        }
        if let finalMessage, let data = try? JSONEncoder().encode(finalMessage) {
            let context = NWConnection.ContentContext(
                identifier: "signaling-final", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
            )
            socket.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        }
        // Local write completion cannot confirm that the Go service handled the preceding frames.
        let context = NWConnection.ContentContext(identifier: "signaling-close", metadata: [frame])
        socket.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        for await reply in closeReplies.stream where reply == expectedReply { return }
    }

    public func abort() {
        closeReplies.continuation.finish()
        socket.cancel()
    }

    @MainActor public func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        let readiness = AsyncThrowingStream<Void, any Error>.makeStream()
        socket.stateUpdateHandler = { state in
            switch state {
            case .ready:
                readiness.continuation.yield()
                readiness.continuation.finish()
            case .waiting(let error), .failed(let error):
                readiness.continuation.finish(throwing: error)
            case .cancelled:
                readiness.continuation.finish(throwing: CancellationError())
            default:
                break
            }
        }
        socket.start(queue: queue)
        try await withTaskCancellationHandler {
            let heartbeat = Task { try await monitorHeartbeat() }
            defer {
                heartbeat.cancel()
                socket.stateUpdateHandler = nil
                socket.cancel()
            }
            var states = readiness.stream.makeAsyncIterator()
            guard try await states.next() != nil else { throw CancellationError() }
            try await register()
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
            socket.receiveMessage { [closeReplies] data, context, _, error in
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
                if let metadata, metadata.opcode == .close {
                    closeReplies.continuation.yield(metadata.closeCode)
                    if metadata.closeCode == Self.replacedInstallationCode {
                        continuation.resume(throwing: SignalingExit.replaced)
                    } else if metadata.closeCode == Self.accessDeniedCode {
                        continuation.resume(throwing: SignalingExit.accessDenied)
                    } else if metadata.closeCode == Self.deviceRemovedCode {
                        continuation.resume(throwing: SignalingExit.deviceRemoved)
                    } else if let data, let reason = String(data: data, encoding: .utf8), !reason.isEmpty {
                        continuation.resume(throwing: SignalingCloseError(reason: reason, code: metadata.closeCode))
                    } else if metadata.closeCode == .protocolCode(.internalServerError) {
                        continuation.resume(throwing: SignalingCloseError(reason: "Go 服务内部错误", code: metadata.closeCode))
                    } else if metadata.closeCode == .protocolCode(.policyViolation) {
                        continuation.resume(throwing: SignalingCloseError(reason: "Go 服务拒绝信令", code: metadata.closeCode))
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

    private func monitorHeartbeat() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: heartbeatInterval)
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
                if await replies.next() == true { continue }
            } catch {
                // The connection may already have failed while writing the ping.
            }
            if !Task.isCancelled { socket.cancel() }
            return
        }
    }
}
