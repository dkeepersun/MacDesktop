import Foundation

public struct InstallationIdentity {
    public let id: String
    public let name: String

    public init(name: String? = nil, defaults: UserDefaults = .standard) {
        self.name = name ?? Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        id = defaults.string(forKey: "installationID") ?? UUID().uuidString
        defaults.set(id, forKey: "installationID")
    }
}

public protocol SignalingConnection: AnyObject {
    @MainActor func send(_ message: SignalingMessage) async throws
    @MainActor func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws
}

public enum SignalingExit: Error { case replaced }

public final class SignalingSocket: SignalingConnection, Sendable {
    public static let defaultAddress = "http://localhost:8080"
    private static let replacedInstallationCode = 4001
    private let socket: URLSessionWebSocketTask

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

        switch components.scheme?.lowercased() {
        case "http", "ws": components.scheme = "ws"
        case "https", "wss": components.scheme = "wss"
        default: return nil
        }
        components.path = "/ws"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        socket = URLSession.shared.webSocketTask(with: url)
    }

    public func send(_ message: SignalingMessage) async throws {
        let data = try JSONEncoder().encode(message)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    @MainActor public func run(
        registering register: @MainActor () async throws -> Void,
        receiving receive: @MainActor (SignalingMessage) async throws -> Void
    ) async throws {
        try await withTaskCancellationHandler {
            socket.resume()
            let heartbeat = Task { try await monitorHeartbeat() }
            defer {
                heartbeat.cancel()
                close()
            }
            do {
                try await register()
                while !Task.isCancelled {
                    let data: Data
                    switch try await socket.receive() {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: continue
                    }
                    try await receive(JSONDecoder().decode(SignalingMessage.self, from: data))
                }
            } catch {
                if socket.closeCode.rawValue == Self.replacedInstallationCode { throw SignalingExit.replaced }
                throw error
            }
        } onCancel: {
            close()
        }
    }

    @MainActor private func monitorHeartbeat() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: heartbeatInterval)
            let deadline = Task {
                try await Task.sleep(for: pongTimeout)
                socket.cancel()
            }
            defer { deadline.cancel() }
            do {
                try await withCheckedThrowingContinuation { (pong: CheckedContinuation<Void, Error>) in
                    socket.sendPing { error in
                        if let error { pong.resume(throwing: error) }
                        else { pong.resume() }
                    }
                }
            } catch {
                if !Task.isCancelled && socket.closeCode == .invalid { socket.cancel() }
                return
            }
        }
    }

    private func close() {
        socket.cancel(with: .goingAway, reason: nil)
    }
}
