import Observation
import OSLog
import RemoteCore

@MainActor @Observable public final class ControllerSessionEngine {
    public private(set) var hosts: [Device] = []
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "Signaling")
    public var name: String
    public private(set) var state = SessionState.idle
    private var cancelledRequest = false
    private let installationID: String
    private let makePeer: MakeSessionPeer
    private let makeConnection: (String) -> (any SignalingConnection)?
    private var address: String?
    private var connectionTask: Task<Void, Never>?
    private var socket: (any SignalingConnection)?
    private var selectedHostID: String?
    private var session: SignalingSession?

    public init(
        name: String, installationID: String, makePeer: @escaping MakeSessionPeer,
        makeConnection: @escaping (String) -> (any SignalingConnection)? = SignalingSocket.init(serverAddress:)
    ) {
        self.name = name
        self.installationID = installationID
        self.makePeer = makePeer
        self.makeConnection = makeConnection
    }

    public func connect(to address: String) {
        guard self.address != address || connectionTask == nil else { return }
        self.address = address
        hosts = []
        socket = nil
        let previous = connectionTask
        previous?.cancel()
        connectionTask = Task {
            await previous?.value
            guard !Task.isCancelled, let connection = makeConnection(address) else { return }
            socket = connection
            defer {
                if selectedHostID != nil {
                    clearSession(Task.isCancelled ? .controllerDisconnected : .networkInterrupted)
                }
                cancelledRequest = false
                if !Task.isCancelled { connectionTask = nil }
                hosts = []
                socket = nil
            }
            do {
                try await connection.run(registering: {
                    try await connection.send(ControllerSignaling.registration(name: self.name, installationID: self.installationID))
                }, receiving: { message in
                    try await self.receive(message, from: connection)
                })
            } catch {
                if !Task.isCancelled {
                    logger.error("控制端信令失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func stop() async {
        let task = connectionTask
        connectionTask = nil
        socket = nil
        task?.cancel()
        await task?.value
    }

    public func requestSession(with host: Device) async throws -> Bool {
        guard let socket, host.role == .host, host.online else { return false }
        if let selectedHostID { return selectedHostID == host.installationID }
        guard !cancelledRequest else { return false }
        selectedHostID = host.installationID
        state = .connecting
        do {
            try await socket.send(SignalingMessage(.sessionRequest(hostInstallationID: host.installationID)))
            return self.socket === socket
        } catch {
            if self.socket === socket {
                clearSession(.networkInterrupted)
                logger.error("控制端会话请求失败：\(error.localizedDescription)")
            }
            throw error
        }
    }

    private func receive(_ message: SignalingMessage, from connection: any SignalingConnection) async throws {
        guard socket === connection else { return }
        do {
            try await handle(message, from: connection)
        } catch {
            guard socket === connection else { return }
            let id: String
            if let session {
                id = session.id
            } else if case let .sessionStarted(startedID, _, _) = message.payload, selectedHostID != nil {
                id = startedID
            } else {
                throw error
            }
            clearSession(.networkInterrupted)
            try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
        }
    }

    private func handle(_ message: SignalingMessage, from connection: any SignalingConnection) async throws {
        switch message.payload {
        case let .deviceList(devices):
            hosts = devices.filter { $0.role == .host && $0.online }
        case let .sessionStarted(id, _, _) where cancelledRequest:
            cancelledRequest = false
            try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .peerEnded)))
        case let .sessionStarted(id, iceServers, _) where selectedHostID != nil && session == nil:
            let session = SignalingSession(id: id, peer: try makePeer(iceServers, .h264))
            self.session = session
            session.peer.onConnectionChange = { [weak self, weak session] change in
                guard let self, let session, self.session === session else { return }
                switch change {
                case .connecting: self.state = .connecting
                case .direct: self.state = .direct
                case .failed: await self.disconnect(reason: .networkInterrupted)
                }
            }
        case .sessionRejected where cancelledRequest:
            cancelledRequest = false
        case let .sessionRejected(reason) where selectedHostID != nil && session == nil:
            clearSession(reason)
        case let .offer(id, sdp) where session?.id == id:
            guard let session, try await session.setRemoteDescription(sdp, type: .offer) else { return }
            guard self.session === session else { return }
            let answer = try await session.peer.makeAnswer()
            guard self.session === session else { return }
            try await session.announce(answer, type: .answer, send: connection.send)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, reason) where session?.id == id:
            clearSession(reason)
        default:
            break
        }
    }

    public func disconnect(reason: DisconnectReason = .peerEnded) async {
        guard selectedHostID != nil else { return }
        let id = session?.id
        cancelledRequest = id == nil
        clearSession(reason)
        if let id {
            try? await socket?.send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
        }
    }

    private func clearSession(_ reason: DisconnectReason) {
        state = .disconnected(reason)
        session?.close()
        session = nil
        selectedHostID = nil
    }
}
