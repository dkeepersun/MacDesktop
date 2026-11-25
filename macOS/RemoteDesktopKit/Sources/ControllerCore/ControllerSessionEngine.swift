import RemoteCore

@MainActor public final class ControllerSessionEngine {
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private let updateHosts: @MainActor ([Device]) -> Void
    private var selectedHostID: String?
    private var session: SignalingSession?

    public init(
        makePeer: @escaping MakeSessionPeer,
        send: @escaping SendSignalingMessage,
        updateHosts: @escaping @MainActor ([Device]) -> Void
    ) {
        self.makePeer = makePeer
        self.send = send
        self.updateHosts = updateHosts
    }

    public func register(name: String, installationID: String) async throws {
        try await send(ControllerSignaling.registration(name: name, installationID: installationID))
    }

    public func requestSession(with host: Device) async throws -> Bool {
        guard host.role == .host, host.online else { return false }
        if let selectedHostID { return selectedHostID == host.installationID }
        selectedHostID = host.installationID
        do {
            try await send(SignalingMessage(.sessionRequest(hostInstallationID: host.installationID)))
            return true
        } catch {
            selectedHostID = nil
            throw error
        }
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .deviceList(devices):
            updateHosts(devices.filter { $0.role == .host && $0.online })
        case let .sessionStarted(id, iceServers) where selectedHostID != nil && session == nil:
            session = SignalingSession(id: id, peer: try makePeer(iceServers, .h264))
        case .sessionRejected where session == nil:
            selectedHostID = nil
        case let .offer(id, sdp) where session?.id == id:
            guard let session, try await session.setRemoteDescription(sdp, type: .offer) else { return }
            let answer = try await session.peer.makeAnswer()
            try await session.announce(answer, type: .answer, send: send)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, _) where session?.id == id:
            session?.close()
            session = nil
            selectedHostID = nil
        default:
            break
        }
    }

    public func close() {
        session?.close()
        session = nil
        selectedHostID = nil
        updateHosts([])
    }
}
