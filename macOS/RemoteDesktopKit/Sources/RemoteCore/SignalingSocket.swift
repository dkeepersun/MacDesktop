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

public enum SignalingClose: Error {
    case registrationReplaced
}

public final class SignalingSocket: SignalingConnection, Sendable {
    public static let defaultAddress = "http://localhost:8080"
    private let socket: URLSessionWebSocketTask

    public init?(serverAddress: String) {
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
            defer { close() }

            // Keep one read pending while registration or SDP handling suspends,
            // so Foundation processes close frames during those operations.
            var reading = Task { try await socket.receive() }
            defer { reading.cancel() }
            do {
                try await register()
                while !Task.isCancelled {
                    let data: Data
                    let frame = try await reading.value
                    reading = Task { try await socket.receive() }
                    switch frame {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: continue
                    }
                    try await receive(JSONDecoder().decode(SignalingMessage.self, from: data))
                }
            } catch {
                if socket.closeCode.rawValue == 4001 { throw SignalingClose.registrationReplaced }
                throw error
            }
        } onCancel: {
            close()
        }
    }

    private func close() {
        socket.cancel(with: .goingAway, reason: nil)
    }
}
