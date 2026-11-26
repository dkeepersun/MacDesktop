import CoreGraphics
import OSLog
import RemoteCore

@MainActor public protocol DisplayCapture: AnyObject {
    var displayBounds: CGRect? { get }
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor public final class HostSessionEngine {
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "Input")
    private let capture: any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private let inject: @MainActor (PostedMouseEvent) -> Bool
    private let injectKey: @MainActor (PostedKeyEvent) -> Bool
    private var session: SignalingSession?
    private var inputTask: Task<Void, Never>?
    private var inputOpen = false
    private var queuedInput: ArraySlice<InputMessage> = []
    private var lastInputID: UInt64?
    private var pendingEchoes: ArraySlice<UInt64> = []
    private var echoRetry: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var pressed: [(button: MouseButton, clickCount: Int)] = []
    private var pressedKeys: [String] = []
    private var inputReleasePending = false
    private var lastPoint = CGPoint.zero

    public init(
        capture: any DisplayCapture,
        inject: (@MainActor (PostedMouseEvent) -> Bool)? = nil,
        injectKey: (@MainActor (PostedKeyEvent) -> Bool)? = nil,
        makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage
    ) {
        let quartz = QuartzInputInjector()
        self.capture = capture
        self.makePeer = makePeer
        self.send = send
        self.inject = inject ?? quartz.post
        self.injectKey = injectKey ?? quartz.post
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers) where session == nil:
            let peer = try makePeer(iceServers, .h264)
            let session = SignalingSession(id: id, peer: peer)
            self.session = session
            startInput(for: session)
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
        if let closeTask {
            await closeTask.value
            return
        }
        guard let session else { return }
        stopReceivingInput(on: session)
        let task = Task {
            await inputTask?.value
            await capture.stop()
            session.close()
            self.session = nil
            closeTask = nil
        }
        closeTask = task
        await task.value
    }

    private func startInput(for session: SignalingSession) {
        inputOpen = true
        lastInputID = nil
        session.peer.onInput = { [weak self, weak session] event in
            guard let self, let session, self.session === session else { return }
            switch event {
            case .opened:
                break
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
        inputTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            while inputOpen, let message = queuedInput.popFirst() {
                if await apply(message.action), inputOpen {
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
        _ = await releaseHeldInput()
    }

    private func releaseHeldInput() async -> Bool {
        let released = await retryRelease { releaseAll() }
        inputReleasePending = !released
        return released
    }

    private func apply(_ action: InputMessage.Action) async -> Bool {
        if inputReleasePending, action != .releaseAll {
            // An injection failure must not carry held modifiers into new input.
            guard releaseAll(), inputOpen else { return false }
            inputReleasePending = false
        }
        switch action {
        case .echo:
            return false
        case .releaseAll:
            return await releaseHeldInput()
        case let .keyDown(code, repeatKey):
            let held = pressedKeys.contains(code)
            guard held == (repeatKey == true),
                  postKey(code, isDown: true, isRepeat: held) else { return false }
            if !held { pressedKeys.append(code) }
        case .keyUp(let code):
            guard pressedKeys.contains(code) else { return false }
            let released = await retryRelease { releaseKey(code) }
            if !released { inputReleasePending = true }
            return released
        case .move(let point):
            if let held = pressed.last {
                return post(.drag(held.button), at: point, clickCount: held.clickCount)
            }
            return post(.move, at: point)
        case let .down(button, count, point):
            guard !pressed.contains(where: { $0.button == button }),
                  post(.down(button), at: point, clickCount: count) else { return false }
            pressed.append((button, count))
        case let .up(button, count, point):
            guard let index = pressed.firstIndex(where: { $0.button == button }) else { return false }
            let released = await retryRelease { post(.up(button), at: point, clickCount: count) }
            guard released else { return false }
            pressed.remove(at: index)
        }
        return true
    }

    private func post(_ kind: PostedMouseEvent.Kind, at point: CGPoint, clickCount: Int = 0) -> Bool {
        guard let bounds = capture.displayBounds, bounds.width >= 1, bounds.height >= 1 else { return false }
        let location = CGPoint(x: bounds.minX + min(point.x * bounds.width, bounds.width - 1),
                               y: bounds.minY + min(point.y * bounds.height, bounds.height - 1))
        guard inject(PostedMouseEvent(kind: kind, point: location, clickCount: clickCount,
                                      flags: modifierFlags())) else { return false }
        lastPoint = location
        return true
    }

    private func modifierFlags(releasing code: String? = nil) -> CGEventFlags {
        pressedKeys.reduce(into: []) { flags, held in
            if held != code, let key = KeyboardCode.virtualKey(for: held), let modifier = KeyboardModifier.matching(key) {
                flags.formUnion(modifier.flags)
            }
        }
    }

    private func postKey(_ code: String, isDown: Bool, isRepeat: Bool = false) -> Bool {
        let key = KeyboardCode.virtualKey(for: code)
        guard key != nil || KeyboardMediaEvent.supports(code) else { return false }
        var flags = modifierFlags(releasing: isDown ? nil : code)
        if isDown, let key, let modifier = KeyboardModifier.matching(key) {
            flags.formUnion(modifier.flags)
        }
        return injectKey(PostedKeyEvent(code: code, virtualKey: key, isDown: isDown, isRepeat: isRepeat, flags: flags))
    }

    private func releaseKey(_ code: String) -> Bool {
        guard postKey(code, isDown: false) else { return false }
        pressedKeys.removeAll { $0 == code }
        return true
    }

    private func releaseAll() -> Bool {
        let flags = modifierFlags()
        for held in pressed.reversed() {
            if inject(PostedMouseEvent(kind: .up(held.button), point: lastPoint,
                                       clickCount: held.clickCount, flags: flags)) {
                pressed.removeAll { $0.button == held.button }
            }
        }
        for code in pressedKeys.reversed() {
            _ = releaseKey(code)
        }
        return pressed.isEmpty && pressedKeys.isEmpty
    }

    private func retryRelease(_ release: () -> Bool) async -> Bool {
        if release() { return true }
        logger.warning("输入松开失败，正在重试")
        for delay in [20, 40, 80] {
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return false }
            if release() { return true }
        }
        logger.error("重试后仍无法松开输入")
        return false
    }
}
