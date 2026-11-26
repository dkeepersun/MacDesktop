import CoreGraphics
import Observation
import OSLog
import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    var displayBounds: CGRect? { get }
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor @Observable public final class HostSessionEngine {
    public private(set) var state = SessionState.idle
    public private(set) var controllerName: String?
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "Input")
    private let makeCapture: () -> any DisplayCapture
    private let cursorSource: (any CursorSource)?
    private let makePeer: MakeHostPeer
    private let send: SendSignalingMessage
    private let inject: @MainActor (PostedMouseEvent) -> Bool
    private var capture: (any DisplayCapture)?
    private var session: SignalingSession?
    private var offerTask: Task<Void, Never>?

    private var inputTask: Task<Void, Never>?
    private var inputOpen = false
    private var queuedInput: ArraySlice<InputMessage> = []
    private var lastInputID: UInt64?
    private var pendingEchoes: ArraySlice<UInt64> = []
    private var echoRetry: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var pressed: [(button: MouseButton, clickCount: Int)] = []
    private var lastPoint = CGPoint.zero

    public init(
        makeCapture: @escaping () -> any DisplayCapture,
        inject: @escaping @MainActor (PostedMouseEvent) -> Bool = QuartzMouseInjector().post,
        cursorSource: (any CursorSource)? = nil,
        makePeer: @escaping MakeHostPeer, send: @escaping SendSignalingMessage
    ) {
        self.makeCapture = makeCapture
        self.cursorSource = cursorSource
        self.makePeer = makePeer
        self.send = send
        self.inject = inject
    }

    public convenience init(
        capture: any DisplayCapture,
        inject: @escaping @MainActor (PostedMouseEvent) -> Bool = QuartzMouseInjector().post,
        cursorSource: (any CursorSource)? = nil,
        makePeer: @escaping MakeHostPeer, send: @escaping SendSignalingMessage
    ) {
        self.init(makeCapture: { capture }, inject: inject, cursorSource: cursorSource, makePeer: makePeer, send: send)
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
                var sentHashes = Set<String>()
                var lastSent: CursorShape?
                cursorSource?.start { [weak self, weak current, weak peer] sample in
                    guard let current, self?.session === current else { return }
                    let reference = CursorShape(hash: sample.hash, hotSpotX: sample.hotSpotX, hotSpotY: sample.hotSpotY)
                    guard reference != lastSent else { return }
                    let shape = sentHashes.contains(sample.hash) ? reference : sample
                    if await peer?.sendCursor(shape) == true {
                        sentHashes.insert(sample.hash)
                        lastSent = reference
                    }
                }
                let previousInput = inputTask
                if previousInput == nil { startInput(for: current) }
                offerTask = Task {
                    do {
                        if let previousInput {
                            await previousInput.value
                            guard session === current else { return }
                            startInput(for: current)
                        }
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
    public func close() async {
        _ = finish(.networkInterrupted, notify: false)
        await cleanupTask?.value
    }

    func endForShutdown() -> Task<Void, Never>? {
        _ = finish(.hostDisconnected, notify: true)
        return cleanupTask
    }

    func signalingDisconnected() { _ = finish(.networkInterrupted, notify: false) }

    private func finish(_ reason: DisconnectReason, notify: Bool) -> Task<Void, Never>? {
        guard let current = session else { return nil }
        let id = current.id
        cursorSource?.stop()
        stopReceivingInput(on: current)
        let previousInput = inputTask
        let previousCapture = capture
        capture = nil
        session = nil
        offerTask?.cancel()
        offerTask = nil
        current.close()
        state = .disconnected(reason)
        controllerName = nil
        let cleanup = Task { [send] in
            let notification = notify ? Task {
                try? await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
            } : nil
            await previousInput?.value
            await previousCapture?.stop()
            _ = await notification?.value
        }
        cleanupTask = cleanup
        return cleanup
    }

    private func startInput(for session: SignalingSession) {
        inputOpen = true
        lastInputID = nil
        session.peer.onInput = { [weak self, weak session] event in
            guard let self, let session, self.session === session else { return }
            switch event {
            case .closed:
                stopReceivingInput(on: session)
            case .message(let message):
                enqueueInput(message, on: session)
            }
        }
    }

    private func enqueueInput(_ message: InputMessage, on session: SignalingSession) {
        guard inputOpen, message.action != .echo, lastInputID.map({ message.eventID > $0 }) ?? true else { return }
        lastInputID = message.eventID
        // During an injection retry the last move still positions the next button transition.
        if case .move = message.action, case .move? = queuedInput.last?.action {
            queuedInput.removeLast()
        }
        queuedInput.append(message)
        drainInput(on: session)
    }

    private func drainInput(on session: SignalingSession) {
        guard inputTask == nil else { return }
        inputTask = Task { [weak self, capture] in
            guard let self else { return }
            while inputOpen, let message = queuedInput.popFirst() {
                if await apply(message.action, capture: capture), inputOpen {
                    echo(message.eventID, on: session.peer)
                }
            }
            queuedInput = []
            if !inputOpen { await finishInput() }
            inputTask = nil
        }
    }

    private func stopReceivingInput(on session: SignalingSession) {
        guard inputOpen else { return }
        inputOpen = false
        session.peer.onInput = nil
        queuedInput = []
        echoRetry?.cancel()
        echoRetry = nil
        pendingEchoes = []
        drainInput(on: session)
    }

    private func echo(_ eventID: UInt64, on peer: any SessionPeer) {
        if pendingEchoes.isEmpty, peer.sendInput(InputMessage(eventID, .echo)) { return }
        guard inputOpen else { return }
        pendingEchoes.append(eventID)
        guard echoRetry == nil else { return }
        echoRetry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self else { return }
                while let first = pendingEchoes.first, peer.sendInput(InputMessage(first, .echo)), inputOpen {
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

    private func finishInput() async {
        _ = await retryRelease { releaseButtons() }
        pressed.removeAll()
    }

    private func apply(_ action: InputMessage.Action, capture: (any DisplayCapture)?) async -> Bool {
        switch action {
        case .echo:
            return false
        case .releaseAll:
            return await retryRelease { releaseButtons() }
        case .move(let point):
            if let held = pressed.last {
                return post(.drag(held.button), at: point, clickCount: held.clickCount, capture: capture)
            }
            return post(.move, at: point, capture: capture)
        case let .down(button, count, point):
            guard !pressed.contains(where: { $0.button == button }),
                  post(.down(button), at: point, clickCount: count, capture: capture) else { return false }
            pressed.append((button, count))
        case let .up(button, count, point):
            guard let index = pressed.firstIndex(where: { $0.button == button }) else { return false }
            let released = await retryRelease { post(.up(button), at: point, clickCount: count, capture: capture) }
            guard released else { return false }
            pressed.remove(at: index)
        }
        return true
    }

    private func post(
        _ kind: PostedMouseEvent.Kind, at point: CGPoint, clickCount: Int = 0, capture: (any DisplayCapture)?
    ) -> Bool {
        guard let bounds = capture?.displayBounds, bounds.width >= 1, bounds.height >= 1 else { return false }
        let location = CGPoint(x: bounds.minX + min(point.x * bounds.width, bounds.width - 1),
                               y: bounds.minY + min(point.y * bounds.height, bounds.height - 1))
        guard inject(PostedMouseEvent(kind: kind, point: location, clickCount: clickCount)) else { return false }
        lastPoint = location
        return true
    }

    private func releaseButtons() -> Bool {
        for held in pressed.reversed() {
            if inject(PostedMouseEvent(kind: .up(held.button), point: lastPoint, clickCount: held.clickCount)) {
                pressed.removeAll { $0.button == held.button }
            }
        }
        return pressed.isEmpty
    }

    private func retryRelease(_ release: () -> Bool) async -> Bool {
        if release() { return true }
        logger.warning("鼠标按钮松开失败，正在重试")
        for delay in [20, 40, 80] {
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return false }
            if release() { return true }
        }
        logger.error("重试后仍无法松开鼠标按钮")
        return false
    }
}
