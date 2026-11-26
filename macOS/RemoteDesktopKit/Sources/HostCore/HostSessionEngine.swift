import CoreGraphics
import Observation
import OSLog
import RemoteCore

public enum DisplayCaptureError: Error {
    case screenRecordingDenied
}

@MainActor public protocol DisplayCapture: AnyObject {
    var displayBounds: CGRect? { get }
    func checkScreenRecording() async throws
    func start(sendingTo sink: any SharedDisplayVideoSink) async throws
    func stop() async
}

@MainActor @Observable public final class HostSessionEngine {
    public private(set) var permissions: HostPermissions
    public private(set) var requestedScreenRecording = false
    private let access: any HostPermissionAccess
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "Input")
    private let capture: any DisplayCapture
    private let makePeer: MakeSessionPeer
    private let send: SendSignalingMessage
    private let inject: @MainActor (PostedMouseEvent) -> Bool
    private var session: SignalingSession?
    private var inputTask: Task<Void, Never>?
    private var inputOpen = false
    private var queuedInput: ArraySlice<InputMessage> = []
    private var lastInputID: UInt64?
    private var pendingEchoes: ArraySlice<UInt64> = []
    private var echoRetry: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var pressed: [(button: MouseButton, clickCount: Int)] = []
    private var lastPoint = CGPoint.zero
    @ObservationIgnored private var permissionMonitor: Task<Void, Never>?
    @ObservationIgnored private var screenCheck: Task<Void, Never>?
    @ObservationIgnored private var screenCheckGeneration: UInt64 = 0
    @ObservationIgnored private var captureCheckGeneration: UInt64?

    public init(
        capture: any DisplayCapture,
        access: any HostPermissionAccess,
        inject: @escaping @MainActor (PostedMouseEvent) -> Bool = QuartzMouseInjector().post,
        makePeer: @escaping MakeSessionPeer, send: @escaping SendSignalingMessage
    ) {
        self.access = access
        self.capture = capture
        self.makePeer = makePeer
        self.send = send
        self.inject = inject
        permissions = HostPermissions(
            screenRecording: access.screenRecordingGranted ? .checking : .missing,
            accessibility: access.accessibilityGranted
        )
        schedulePermissionCheck()
        permissionMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                self?.schedulePermissionCheck()
            }
        }
    }

    deinit {
        permissionMonitor?.cancel()
        screenCheck?.cancel()
    }

    public func requestPermission(_ permission: PrivacySettings) {
        if permission == .screenRecording { requestedScreenRecording = true }
        access.requestAuthorization(permission)
        access.openSettings(permission.url)
        schedulePermissionCheck()
    }

    public func refreshPermissions() async {
        schedulePermissionCheck()
        await screenCheck?.value
    }

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers) where session == nil:
            schedulePermissionCheck()
            if permissions.accessibility && permissions.screenRecording == .checking {
                await screenCheck?.value
                guard session == nil else { return }
            }
            if let reason = permissions.unavailablePermissionReason {
                try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
                return
            }
            let peer = try makePeer(iceServers, .h264)
            let session = SignalingSession(id: id, peer: peer)
            self.session = session
            startInput(for: session)
            let sink = try peer.addSharedDisplayTrack()
            try peer.createDataChannel(label: inputChannelLabel)
            if permissions.screenRecording == .checking {
                invalidateScreenCheck()
                captureCheckGeneration = screenCheckGeneration
            }
            let generation = screenCheckGeneration
            defer {
                if captureCheckGeneration == generation { captureCheckGeneration = nil }
            }
            do {
                try await capture.start(sendingTo: sink)
            } catch DisplayCaptureError.screenRecordingDenied {
                recordCaptureResult(.needsRestart, generation: generation)
                await close()
                let reason: DisconnectReason = permissions.accessibility
                    ? .hostScreenRecordingMissing : .hostPermissionsMissing
                try await send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
                return
            }
            if permissions.screenRecording == .checking {
                recordCaptureResult(.available, generation: generation)
            }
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
        _ = await retryRelease { releaseButtons() }
        pressed.removeAll()
    }

    private func apply(_ action: InputMessage.Action) async -> Bool {
        switch action {
        case .echo:
            return false
        case .releaseAll:
            return await retryRelease { releaseButtons() }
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

    private func schedulePermissionCheck() {
        guard access.screenRecordingGranted else {
            if permissions.screenRecording != .missing { invalidateScreenCheck() }
            publishPermissions(screenRecording: .missing)
            return
        }

        let screen = permissions.screenRecording == .missing ? .checking : permissions.screenRecording
        publishPermissions(screenRecording: screen)
        guard screen == .checking, screenCheck == nil, captureCheckGeneration != screenCheckGeneration else { return }

        screenCheckGeneration &+= 1
        let generation = screenCheckGeneration
        screenCheck = Task { [weak self, capture] in
            let outcome: HostPermissions.ScreenRecording
            do {
                try await capture.checkScreenRecording()
                outcome = .available
            } catch DisplayCaptureError.screenRecordingDenied {
                outcome = .needsRestart
            } catch {
                // Retry a transient capture failure on the next permission check.
                outcome = .checking
            }
            guard !Task.isCancelled else { return }
            self?.finishScreenCheck(outcome, generation: generation)
        }
    }

    private func finishScreenCheck(_ outcome: HostPermissions.ScreenRecording, generation: UInt64) {
        guard generation == screenCheckGeneration else { return }
        screenCheck = nil
        publishPermissions(screenRecording: access.screenRecordingGranted ? outcome : .missing)
    }

    private func invalidateScreenCheck() {
        screenCheckGeneration &+= 1
        screenCheck?.cancel()
        screenCheck = nil
    }

    private func recordCaptureResult(_ outcome: HostPermissions.ScreenRecording, generation: UInt64) {
        guard generation == screenCheckGeneration else { return }
        if access.screenRecordingGranted {
            publishPermissions(screenRecording: outcome)
        } else {
            schedulePermissionCheck()
        }
    }

    private func publishPermissions(screenRecording: HostPermissions.ScreenRecording) {
        let current = HostPermissions(screenRecording: screenRecording, accessibility: access.accessibilityGranted)
        if current != permissions { permissions = current }
    }
}
