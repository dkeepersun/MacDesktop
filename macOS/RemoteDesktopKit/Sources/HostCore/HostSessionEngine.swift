import CoreGraphics
import OSLog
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

    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "Input")
    private let inject: @MainActor (PostedMouseEvent) -> Bool
    private var pressed: [(button: MouseButton, count: Int)] = []
    private var lastPoint = CGPoint.zero

    private var pendingEchoes: ArraySlice<UInt64> = []
    private var echoRetry: Task<Void, Never>?
    private var releasePending = false

    public init(
        capture: any DisplayCapture, inject: @escaping @MainActor (PostedMouseEvent) -> Bool = QuartzMouseInjector().post,
        makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage
    ) {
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
                case .closed:
                    session.peer.onInput = nil
                    finishInput()
                case .message(let message):
                    if apply(message.action) { echo(message.eventID, on: session.peer) }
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
        finishInput()
        await capture.stop()
        session.close()
        self.session = nil
    }

    private func apply(_ action: InputMessage.Action) -> Bool {
        if releasePending && !releaseButtons() { return false }
        func post(_ type: CGEventType, _ point: CGPoint, _ button: MouseButton, _ count: Int) -> Bool {
            guard let bounds = capture.displayBounds, bounds.width >= 1, bounds.height >= 1 else { return false }
            let location = CGPoint(x: bounds.minX + min(point.x * bounds.width, bounds.width - 1),
                                   y: bounds.minY + min(point.y * bounds.height, bounds.height - 1))
            guard inject(PostedMouseEvent(type: type, point: location, button: button, clickCount: count)) else { return false }
            lastPoint = location
            return true
        }

        switch action {
        case .echo: return false
        case .releaseAll: return releaseButtons()
        case let .move(point):
            guard let held = pressed.last else { return post(.mouseMoved, point, .left, 0) }
            return post(held.button == .left ? .leftMouseDragged : .rightMouseDragged, point, held.button, held.count)
        case let .down(button, count, point):
            guard post(button == .left ? .leftMouseDown : .rightMouseDown, point, button, count) else { return false }
            pressed.removeAll { $0.button == button }
            pressed.append((button, count))
        case let .up(button, count, point):
            guard pressed.contains(where: { $0.button == button }) else { return false }
            if !post(button.upEventType, point, button, count) {
                logger.error("鼠标按钮松开失败，正在重试")
                guard post(button.upEventType, point, button, count) else { return false }
            }
            pressed.removeAll { $0.button == button }
        }
        return true
    }

    private func echo(_ id: UInt64, on peer: any SessionPeer) {
        if pendingEchoes.isEmpty, peer.sendInput(InputMessage(id, .echo)) { return }
        pendingEchoes.append(id)
        guard echoRetry == nil else { return }
        echoRetry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                while let first = pendingEchoes.first, peer.sendInput(InputMessage(first, .echo)) {
                    pendingEchoes.removeFirst()
                }
                if pendingEchoes.isEmpty {
                    pendingEchoes = []
                    echoRetry = nil
                    return
                }
            }
        }
    }

    private func finishInput() {
        echoRetry?.cancel()
        echoRetry = nil
        pendingEchoes = []
        guard !releaseButtons() else { return }
        logger.error("断开时未能松开鼠标按钮，正在重试")
        if !releaseButtons() {
            logger.error("重试后仍有 \(self.pressed.count) 个鼠标按钮无法松开")
            pressed.removeAll()
            releasePending = false
        }
    }

    private func releaseButtons() -> Bool {
        for held in pressed.reversed() {
            if inject(PostedMouseEvent(type: held.button.upEventType,
                                       point: lastPoint, button: held.button, clickCount: held.count)) {
                pressed.removeAll { $0.button == held.button }
            }
        }
        releasePending = !pressed.isEmpty
        return !releasePending
    }
}

private extension MouseButton {
    var upEventType: CGEventType { self == .left ? .leftMouseUp : .rightMouseUp }
}
