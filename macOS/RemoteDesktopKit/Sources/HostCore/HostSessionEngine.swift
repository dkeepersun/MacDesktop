import Observation
import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor @Observable public final class HostSessionEngine {
    public private(set) var state = SessionState.idle
    public private(set) var controllerName: String?
    private let makeCapture: () -> any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private var capture: (any DisplayCapture)?
    private var session: SignalingSession?
    private var offerTask: Task<Void, Never>?

    public init(makeCapture: @escaping () -> any DisplayCapture, makePeer: @escaping MakeSessionPeer,
                send: @escaping SendSignalingMessage) {
        self.makeCapture = makeCapture
        self.makePeer = makePeer
        self.send = send
    }

    public convenience init(capture: any DisplayCapture, makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage) {
        self.init(makeCapture: { capture }, makePeer: makePeer, send: send)
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers, name) where session == nil:
            state = .connecting
            do {
                let peer = try makePeer(iceServers, .h264)
                let current = SignalingSession(id: id, peer: peer)
                session = current
                controllerName = name
                let capture = makeCapture()
                self.capture = capture
                peer.onPathChange = { [weak self, weak current] path in
                    guard let self, let current, self.session === current else { return }
                    switch path {
                    case .direct: self.state = .direct
                    case .connecting: self.state = .connecting
                    case .failed: await self.finish(.networkInterrupted, notify: true)?.value
                    }
                }
                let sink = try peer.addSharedDisplayTrack()
                try peer.createDataChannel(label: inputChannelLabel)
                offerTask = Task {
                    do {
                        try Task.checkCancellation()
                        try await capture.start(sendingTo: sink)
                        guard session === current else { await capture.stop(); return }
                        let offer = try await peer.makeOffer()
                        guard session === current else { return }
                        try await current.announce(offer, type: .offer, send: send)
                    } catch {
                        if session === current { await finish(.networkInterrupted, notify: true)?.value }
                    }
                }
            } catch {
                if session != nil {
                    _ = finish(.networkInterrupted, notify: true)
                } else {
                    state = .disconnected(.networkInterrupted)
                    try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
                }
            }
        case let .sessionEnded(id, reason) where session?.id == id:
            _ = finish(reason, notify: false)
        case let .answer(id, sdp) where session?.id == id:
            session?.receiveDescription(sdp, type: .answer, send: send) { [weak self] in
                await self?.finish(.networkInterrupted, notify: true)?.value
            }
        case let .iceCandidate(id, candidate) where session?.id == id:
            session?.addRemoteCandidate(candidate)
        default:
            break
        }
    }

    public func disconnect() async { await finish(.peerEnded, notify: true)?.value }
    public func close() async { await finish(.networkInterrupted, notify: false)?.value }

    func signalingDisconnected() { _ = finish(.networkInterrupted, notify: false) }

    private func finish(_ reason: DisconnectReason, notify: Bool) -> Task<Void, Never>? {
        guard let current = session else { return nil }
        let id = current.id
        let previousCapture = capture
        capture = nil
        session = nil
        offerTask?.cancel()
        offerTask = nil
        current.close()
        state = .disconnected(reason)
        controllerName = nil
        return Task { [send] in
            let notification = notify ? Task {
                try? await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
            } : nil
            await previousCapture?.stop()
            _ = await notification?.value
        }
    }
}
