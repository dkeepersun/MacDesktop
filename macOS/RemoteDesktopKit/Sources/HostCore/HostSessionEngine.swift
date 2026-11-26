import Observation
import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor @Observable public final class HostSessionEngine {
    public private(set) var state = SessionState.idle
    public private(set) var controllerName: String?
    private var captureWork: Task<Void, Error>?
    private let capture: any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private var session: SignalingSession?

    public init(capture: any DisplayCapture, makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage) {
        self.capture = capture
        self.makePeer = makePeer
        self.send = send
    }

    public func receive(_ message: SignalingMessage) async throws {
        do {
            try await handle(message)
        } catch {
            if let session {
                let cleanup = finish(.networkInterrupted)
                try await send(SignalingMessage(.sessionEnded(sessionID: session.id, reason: .networkInterrupted)))
                _ = await cleanup?.result
            } else if case let .sessionStarted(id, _, _) = message.payload, state == .connecting {
                state = .disconnected(.networkInterrupted)
                controllerName = nil
                try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
            }
        }
    }

    private func handle(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers, name) where session == nil:
            state = .connecting
            controllerName = name
            let peer = try makePeer(iceServers, .h264)
            let session = SignalingSession(id: id, peer: peer)
            self.session = session
            peer.onConnectionChange = { [weak self, weak session] change in
                guard let self, let session, self.session === session else { return }
                switch change {
                case .connecting: self.state = .connecting
                case .direct: self.state = .direct
                case .failed: await self.disconnect(reason: .networkInterrupted)
                }
            }
            let sink = try peer.addSharedDisplayTrack()
            try peer.createDataChannel(label: inputChannelLabel)
            let previous = captureWork
            let start = Task { [capture] in
                _ = await previous?.result
                try await capture.start(sendingTo: sink)
            }
            captureWork = start
            try await start.value
            guard self.session === session else { return }
            let offer = try await peer.makeOffer()
            guard self.session === session else { return }
            try await session.announce(offer, type: .offer, send: send)
        case let .answer(id, sdp) where session?.id == id:
            try await session?.setRemoteDescription(sdp, type: .answer)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, reason) where session?.id == id:
            await close(reason: reason)
        default:
            break
        }
    }

    public func register(name: String, installationID: String) async throws {
        try await send(HostSignaling.registration(name: name, installationID: installationID))
    }

    public func disconnect(reason: DisconnectReason = .peerEnded) async {
        guard let session else { return }
        let cleanup = finish(reason)
        try? await send(SignalingMessage(.sessionEnded(sessionID: session.id, reason: reason)))
        _ = await cleanup?.result
    }

    public func close(reason: DisconnectReason = .networkInterrupted) async {
        _ = await finish(reason)?.result
    }

    private func finish(_ reason: DisconnectReason) -> Task<Void, Error>? {
        guard let session else { return nil }
        self.session = nil
        session.close()
        controllerName = nil
        state = .disconnected(reason)
        let previous = captureWork
        let cleanup = Task<Void, Error> { [capture] in
            _ = await previous?.result
            await capture.stop()
        }
        captureWork = cleanup
        return cleanup
    }
}
