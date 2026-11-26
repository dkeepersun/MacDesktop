import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor public final class HostSessionEngine {
    private let capture: any DisplayCapture
    private let cursorSource: (any CursorSource)?
    private let makePeer: MakeHostPeer
    private let send: SendSignalingMessage
    private var session: SignalingSession?

    public init(
        capture: any DisplayCapture, cursorSource: (any CursorSource)? = nil,
        makePeer: @escaping MakeHostPeer, send: @escaping SendSignalingMessage
    ) {
        self.cursorSource = cursorSource
        self.capture = capture
        self.makePeer = makePeer
        self.send = send
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers) where session == nil:
            let peer = try makePeer(iceServers, .h264)
            let session = SignalingSession(id: id, peer: peer)
            self.session = session
            let sink = try peer.addSharedDisplayTrack()
            try peer.createDataChannel(label: inputChannelLabel)
            var sentHashes = Set<String>()
            var lastSent: CursorShape?
            cursorSource?.start { [weak peer] sample in
                let reference = CursorShape(hash: sample.hash, hotSpotX: sample.hotSpotX, hotSpotY: sample.hotSpotY)
                guard reference != lastSent else { return }
                let shape = sentHashes.contains(sample.hash) ? reference : sample
                if await peer?.sendCursor(shape) == true {
                    sentHashes.insert(sample.hash)
                    lastSent = reference
                }
            }
            try await capture.start(sendingTo: sink)
            let offer = try await peer.makeOffer()
            try await session.announce(offer, type: .offer, send: send)
        case let .answer(id, sdp) where session?.id == id:
            try await session?.setRemoteDescription(sdp, type: .answer)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, _) where session?.id == id:
            await close()
        default:
            break
        }
    }

    public func register(name: String, installationID: String) async throws {
        try await send(HostSignaling.registration(name: name, installationID: installationID))
    }

    public func close() async {
        guard let session else { return }
        cursorSource?.stop()
        await capture.stop()
        session.close()
        self.session = nil
    }
}
