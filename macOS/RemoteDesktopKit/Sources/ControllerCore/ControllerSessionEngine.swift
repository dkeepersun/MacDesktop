import Observation
import OSLog
import RemoteCore

@MainActor @Observable public final class ControllerSessionEngine {
    public private(set) var hosts: [Device] = []
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "Signaling")
    public var name: String
    public private(set) var state: SessionState = .idle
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

    public func stop() async {
        connectionTask?.cancel()
        await connectionTask?.value
        address = nil
    }

    public func connect(to address: String) {
        guard self.address != address else { return }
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
                if state.active {
                    state = .disconnected(Task.isCancelled ? .controllerDisconnected : .networkInterrupted)
                }
                clearSession()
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

    public func requestSession(with host: Device) async throws -> Bool {
        guard let socket, host.role == .host, host.online else { return false }
        if let selectedHostID { return state.active && selectedHostID == host.installationID }
        state = .connecting
        selectedHostID = host.installationID
        do {
            try await socket.send(SignalingMessage(.sessionRequest(hostInstallationID: host.installationID)))
            return self.socket === socket
        } catch {
            if self.socket === socket {
                state = .disconnected(.networkInterrupted)
                selectedHostID = nil
                logger.error("控制端会话请求失败：\(error.localizedDescription)")
            }
            throw error
        }
    }

    private func receive(_ message: SignalingMessage, from connection: any SignalingConnection) async throws {
        guard socket === connection else { return }
        switch message.payload {
        case let .deviceList(devices):
            hosts = devices.filter { $0.role == .host && $0.online }
        case let .sessionStarted(id, servers, _) where selectedHostID != nil && session == nil:
            guard state.active else {
                clearSession()
                try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .peerEnded)))
                return
            }
            do {
                let peer = try makePeer(servers, .h264)
                let current = SignalingSession(id: id, peer: peer, changed: { [weak self] in
                    self?.state = $0
                }, failed: { [weak self] in await self?.disconnect(.networkInterrupted) })
                session = current
            } catch {
                state = .disconnected(.networkInterrupted)
                clearSession()
                try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
            }
        case let .sessionRejected(reason) where session == nil:
            if state.active { state = .disconnected(reason) }
            clearSession()
        case let .offer(id, sdp) where session?.id == id:
            guard let session else { return }
            session.enqueue {
                guard try await session.setRemoteDescription(sdp, type: .offer), self.session === session else { return }
                let answer = try await session.peer.makeAnswer()
                try await session.announce(answer, type: .answer, send: connection.send)
            }
        case let .iceCandidate(id, candidate) where session?.id == id:
            guard let session else { return }
            session.enqueue { try await session.addRemoteCandidate(candidate) }
        case let .sessionEnded(id, reason) where session?.id == id:
            state = .disconnected(reason)
            clearSession()
        default:
            break
        }
    }

    public func disconnect(_ reason: DisconnectReason = .peerEnded) async {
        guard state.active else { return }
        state = .disconnected(reason)
        // A pending request must consume its reply before the next request.
        guard let session else { return }
        clearSession()
        try? await socket?.send(SignalingMessage(.sessionEnded(sessionID: session.id, reason: reason)))
    }

    private func clearSession() {
        session?.close()
        session = nil
        selectedHostID = nil
    }
}
