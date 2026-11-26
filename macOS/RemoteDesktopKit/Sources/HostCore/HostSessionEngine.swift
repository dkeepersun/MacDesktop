import CoreGraphics
import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    var displayBounds: CGRect? { get }
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor public final class HostSessionEngine {
    private let capture: any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private var session: SignalingSession?

    private let inject: @MainActor (PostedMouseEvent) -> Bool
    private var pressed: [(button: MouseButton, count: Int)] = []
    private var lastPoint = CGPoint.zero

    public init(capture: any DisplayCapture, inject: @escaping @MainActor (PostedMouseEvent) -> Bool = QuartzMouseInjector().post, makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage) {
        self.inject = inject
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
            peer.onInput = { [weak self, weak session] event in
                guard let self, let session, self.session === session else { return }
                switch event {
                case .closed: _ = releaseButtons()
                case .message(let message):
                    if apply(message.action) { session.peer.sendInput(InputMessage(message.eventID, .echo)) }
                }
            }
            let sink = try peer.addSharedDisplayTrack()
            try peer.createDataChannel(label: inputChannelLabel)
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
        session.peer.onInput = nil
        _ = releaseButtons()
        await capture.stop()
        session.close()
        self.session = nil
    }

    private func apply(_ action: InputMessage.Action) -> Bool {
        switch action {
        case .releaseAll: return releaseButtons()
        case .echo: return false
        default: break
        }
        guard let bounds = capture.displayBounds, bounds.width >= 1, bounds.height >= 1 else { return false }
        func location(_ point: CGPoint) -> CGPoint {
            CGPoint(x: bounds.minX + min(point.x * bounds.width, bounds.width - 1),
                    y: bounds.minY + min(point.y * bounds.height, bounds.height - 1))
        }
        let event: PostedMouseEvent
        switch action {
        case let .move(point):
            let held = pressed.last
            let type: CGEventType = switch held?.button {
            case .left: .leftMouseDragged
            case .right: .rightMouseDragged
            case nil: .mouseMoved
            }
            event = PostedMouseEvent(type: type, point: location(point), button: held?.button ?? .left, clickCount: held?.count ?? 0)
        case let .down(button, count, point):
            event = PostedMouseEvent(type: button == .left ? .leftMouseDown : .rightMouseDown,
                                     point: location(point), button: button, clickCount: count)
        case let .up(button, count, point):
            guard pressed.contains(where: { $0.button == button }) else { return false }
            event = PostedMouseEvent(type: button == .left ? .leftMouseUp : .rightMouseUp,
                                     point: location(point), button: button, clickCount: count)
        case .echo, .releaseAll: return false
        }
        guard inject(event) else { return false }
        lastPoint = event.point
        switch action {
        case let .down(button, count, _):
            pressed.removeAll { $0.button == button }
            pressed.append((button, count))
        case let .up(button, _, _): pressed.removeAll { $0.button == button }
        default: break
        }
        return true
    }

    private func releaseButtons() -> Bool {
        for held in pressed.reversed() {
            if inject(PostedMouseEvent(type: held.button == .left ? .leftMouseUp : .rightMouseUp,
                                       point: lastPoint, button: held.button, clickCount: held.count)) {
                pressed.removeAll { $0.button == held.button }
            }
        }
        return pressed.isEmpty
    }
}
