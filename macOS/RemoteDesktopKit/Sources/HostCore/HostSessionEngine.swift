import Observation
import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor @Observable public final class HostSessionEngine {
    public private(set) var state: SessionState = .idle
    public private(set) var controllerName: String?
    private let makeCapture: @MainActor () -> any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private var session: SignalingSession?
    private var capture: (any DisplayCapture)?

    public init(capture: @escaping @autoclosure @MainActor () -> any DisplayCapture,
                makePeer: @escaping MakeSessionPeer, initialState: SessionState = .idle, send: @escaping SendSignalingMessage) {
        state = initialState
        makeCapture = capture
        self.makePeer = makePeer
        self.send = send
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, servers, name) where session == nil:
            controllerName = name
            state = .connecting
            do {
                let peer = try makePeer(servers, .h264)
                let current = SignalingSession(id: id, peer: peer, changed: { [weak self] in
                    self?.state = $0
                }, failed: { [weak self] in await self?.disconnect(.networkInterrupted) })
                session = current
                let capture = makeCapture()
                self.capture = capture
                let track = try peer.addSharedDisplayTrack()
                try peer.createDataChannel(label: inputChannelLabel)
                current.enqueue {
                    try await capture.start(sendingTo: track)
                    guard self.session === current else { await capture.stop(); return }
                    let offer = try await peer.makeOffer()
                    try await current.announce(offer, type: .offer, send: self.send)
                }
            } catch {
                await finish(id: id, reason: .networkInterrupted, notify: true)
            }
        case let .answer(id, sdp) where session?.id == id:
            guard let session else { return }
            session.enqueue { try await session.setRemoteDescription(sdp, type: .answer) }
        case let .iceCandidate(id, candidate) where session?.id == id:
            guard let session else { return }
            session.enqueue { try await session.addRemoteCandidate(candidate) }
        case let .sessionEnded(id, reason) where session?.id == id:
            await finish(id: id, reason: reason, notify: false)
        default: break
        }
    }

    public func register(name: String, installationID: String) async throws {
        try await send(HostSignaling.registration(name: name, installationID: installationID))
    }

    public func close() async {
        guard let session else { return }
        await finish(id: session.id, reason: .networkInterrupted, notify: false)
    }

    public func disconnect(_ reason: DisconnectReason = .peerEnded) async {
        guard let session else { return }
        await finish(id: session.id, reason: reason, notify: true)
    }

    private func finish(id: String, reason: DisconnectReason, notify: Bool) async {
        session?.close()
        session = nil
        controllerName = nil
        state = .disconnected(reason)
        let oldCapture = capture
        capture = nil
        if notify { try? await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason))) }
        await oldCapture?.stop()
    }
}
