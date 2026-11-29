import Foundation
import Network
import OSLog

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

public enum SignalingExit: Error, Equatable {
    case replaced, deviceRemoved
    /// `4003` from a Go service that predates D-10: it wants the access key, which this App no longer has.
    case accessDenied
    /// The Go service registers only signed-in devices (D-10): the registration had no device credential.
    case accountRequired
    /// The Go service refused the device credential: unknown, revoked, or issued to another installation.
    /// The App forgets it and asks to sign in again.
    case credentialRejected
    /// The Go service requires a newer protocol. `nil` when its close reason names no usable App version.
    case upgradeRequired(minimumAppVersion: String?)
    /// `4008`: the share code a controller registered with does not work (DKS-488): unknown, replaced, or its host
    /// is gone. `reason` is the Go service's prompt, such as 「主机已更换分享码」.
    case shareCodeEnded(reason: String)
    /// `4009`: the Go service turns the share code away for now, for a reason that is not the code's, such as too many
    /// controllers on the host. The App shows `reason` and keeps the code.
    case shareCodeRefused(reason: String)

    public static func upgradePrompt(minimumAppVersion: String?) -> String {
        minimumAppVersion.map { "请升级到 \($0) 或更高版本" } ?? "请升级到最新版本"
    }
}

package struct SignalingCloseError: LocalizedError {
    let reason: String
    package let code: NWProtocolWebSocket.CloseCode
    package var errorDescription: String? { reason }
}

public final class SignalingSocket: SignalingConnection, Sendable {
    private static let replacedInstallationCode = NWProtocolWebSocket.CloseCode.privateCode(4001)
    private static let accessDeniedCode = NWProtocolWebSocket.CloseCode.privateCode(4003)
    private static let deviceRemovedCode = NWProtocolWebSocket.CloseCode.privateCode(4005)
    private static let upgradeRequiredCode = NWProtocolWebSocket.CloseCode.privateCode(4006)
    private static let credentialRejectedCode = NWProtocolWebSocket.CloseCode.privateCode(4007)
    private static let shareCodeEndedCode = NWProtocolWebSocket.CloseCode.privateCode(4008)
    private static let shareCodeRefusedCode = NWProtocolWebSocket.CloseCode.privateCode(4009)
    private let socket: NWConnection
    private let logger: Logger
    private let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.signaling")
    private let heartbeatInterval: Duration
    private let pongTimeout: Duration
    private let closeReplies = AsyncStream.makeStream(
        of: NWProtocolWebSocket.CloseCode.self, bufferingPolicy: .bufferingNewest(1)
    )
    @MainActor private var closeTask: Task<Void, Never>?

    /// Pass the App's own `logSubsystem`, so diagnostic exports include signaling notices.
    public convenience init?(serverAddress: String, logSubsystem: String = "com.dkeepersun.macdesktop") {
        self.init(serverAddress: serverAddress, heartbeatInterval: .seconds(15), pongTimeout: .seconds(10),
                  logSubsystem: logSubsystem)
    }

    package init?(serverAddress: String, heartbeatInterval: Duration, pongTimeout: Duration,
                  logSubsystem: String = "com.dkeepersun.macdesktop") {
        self.heartbeatInterval = heartbeatInterval
        self.pongTimeout = pongTimeout
        logger = Logger(subsystem: logSubsystem, category: "Signaling")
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
                guard let data = try await receiveFrame() else { continue }
                let message: SignalingMessage
                do {
                    message = try JSONDecoder().decode(SignalingMessage.self, from: data)
                } catch let unknown as SignalingMessage.UnknownType {
                    logger.notice("Ignored unknown signaling message type \(unknown.type.prefix(64), privacy: .public)")
                    continue
                }
                try await receive(message)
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
                    } else if metadata.closeCode == Self.credentialRejectedCode {
                        continuation.resume(throwing: SignalingExit.credentialRejected)
                    } else if metadata.closeCode == Self.shareCodeEndedCode {
                        let reason = data.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
                        continuation.resume(throwing: SignalingExit.shareCodeEnded(reason: reason ?? "分享码无效或已更换"))
                    } else if metadata.closeCode == Self.shareCodeRefusedCode {
                        let reason = data.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
                        continuation.resume(throwing: SignalingExit.shareCodeRefused(reason: reason ?? "暂时连不上这台主机，请稍后再试"))
                    } else if metadata.closeCode == Self.upgradeRequiredCode, Self.requiresAccount(closeReason: data) {
                        continuation.resume(throwing: SignalingExit.accountRequired)
                    } else if metadata.closeCode == Self.upgradeRequiredCode {
                        continuation.resume(throwing: SignalingExit.upgradeRequired(
                            minimumAppVersion: Self.minimumAppVersion(inCloseReason: data)
                        ))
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

    /// The Go service closes a registration without a device credential with `4006` and a reason that starts with
    /// 需要登录, so Apps that registered with the access key stop and ask to upgrade (D-10).
    private static func requiresAccount(closeReason data: Data?) -> Bool {
        data.flatMap { String(data: $0, encoding: .utf8) }?.hasPrefix("需要登录") == true
    }

    /// The Go service's close reason is the prompt 「请升级到 x.y 或更高版本」, which older Apps show as is.
    /// Only a plain version number is taken from it, the same form the Go service accepts as its minimum.
    private static func minimumAppVersion(inCloseReason data: Data?) -> String? {
        guard let data, let reason = String(data: data, encoding: .utf8),
              let match = reason.wholeMatch(of: /请升级到 ([0-9][0-9A-Za-z.+\-]{0,31}) 或更高版本/) else { return nil }
        return String(match.1)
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
