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
    @ObservationIgnored private var captureStartup: Task<Void, Error>?
    @ObservationIgnored private var rejectingSessionID: String?
    @ObservationIgnored private var permissionWait: (
        sessionID: String, updates: AsyncStream<Void>.Continuation, cancelled: Bool
    )?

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

    public func receive(_ message: SignalingMessage) async throws {
        switch message.payload {
        case let .sessionStarted(id, iceServers) where session == nil && permissionWait == nil:
            schedulePermissionCheck()
            if shouldWaitForScreenCheck {
                guard await waitForScreenCheck(sessionID: id) else { return }
            }
            guard !Task.isCancelled else { return }
            if try await rejectIfMissingPermissions(sessionID: id) { return }
            let peer = try makePeer(iceServers, .h264)
            let session = SignalingSession(id: id, peer: peer)
            self.session = session
            startInput(for: session)
            let sink = try peer.addSharedDisplayTrack()
            try peer.createDataChannel(label: inputChannelLabel)
            guard try await startCapture(for: session, sendingTo: sink) else { return }

            let offer: Result<String, any Error>
            do { offer = .success(try await peer.makeOffer()) }
            catch { offer = .failure(error) }
            guard try await canContinueStarting(session) else { return }
            let sdp = try offer.get()
            if permissions.screenRecording == .checking {
                guard try await startCapture(for: session, sendingTo: sink, replacingCapture: true) else { return }
            }
            try await session.announce(sdp, type: .offer, send: send)
        case let .answer(id, sdp) where session?.id == id:
            try await session?.setRemoteDescription(sdp, type: .answer)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, _) where session?.id == id || permissionWait?.sessionID == id:
            await close()
        default:
            break
        }
    }

    private func startCapture(
        for session: SignalingSession, sendingTo sink: any SharedDisplayVideoSink, replacingCapture: Bool = false
    ) async throws -> Bool {
        var hasCapture = replacingCapture
        while true {
            if permissions.screenRecording == .checking {
                invalidateScreenCheck()
                captureCheckGeneration = screenCheckGeneration
            }
            let generation = screenCheckGeneration
            defer {
                if captureCheckGeneration == generation { captureCheckGeneration = nil }
            }
            let startup = Task { [capture, hasCapture] in
                try Task.checkCancellation()
                if hasCapture {
                    await capture.stop()
                    try Task.checkCancellation()
                }
                try await capture.start(sendingTo: sink)
            }
            captureStartup = startup
            let result = await startup.result
            guard self.session === session, closeTask == nil, !Task.isCancelled else { return false }
            captureStartup = nil
            switch result {
            case .success:
                if permissions.screenRecording == .checking {
                    recordCaptureResult(.available, generation: generation)
                }
                guard try await canContinueStarting(session) else { return false }
                if permissions.screenRecording != .checking { return true }
                // A successful start under an older grant cannot verify the current one.
                hasCapture = true
            case .failure(let error as DisplayCaptureError) where error == .screenRecordingDenied:
                recordCaptureResult(.needsRestart, generation: generation)
                guard try await canContinueStarting(session) else { return false }
                hasCapture = false
            case .failure(let error):
                guard try await canContinueStarting(session) else { return false }
                throw error
            }
        }
    }

    private func canContinueStarting(_ session: SignalingSession) async throws -> Bool {
        guard self.session === session, closeTask == nil, !Task.isCancelled else { return false }
        schedulePermissionCheck()
        if shouldWaitForScreenCheck {
            guard await waitForScreenCheck(sessionID: session.id) else { return false }
        }
        guard self.session === session, closeTask == nil, !Task.isCancelled else { return false }
        return try await !rejectIfMissingPermissions(sessionID: session.id)
    }

    private func rejectIfMissingPermissions(sessionID: String) async throws -> Bool {
        guard let reason = permissions.unavailablePermissionReason() else { return false }
        if session?.id == sessionID { await close() }
        guard !Task.isCancelled else { return true }
        rejectingSessionID = sessionID
        defer {
            if rejectingSessionID == sessionID { rejectingSessionID = nil }
        }
        try await send(SignalingMessage(.sessionEnded(sessionID: sessionID, reason: reason)))
        return true
    }

    public func register(name: String, installationID: String) async throws {
        try await send(HostSignaling.registration(name: name, installationID: installationID))
    }

    public func runSignaling(on connection: any SignalingConnection, name: String, installationID: String) async throws {
        var admission: (sessionID: String, task: Task<Void, Never>)?
        var admissionGeneration: UInt64 = 0
        var admissionError: (any Error)?
        var signaling: Task<Void, Error>?
        let reader = Task {
            try await connection.run(registering: {
                try await self.register(name: name, installationID: installationID)
            }, receiving: { message in
                switch message.payload {
                case let .sessionStarted(id, _):
                    guard self.session == nil, admission?.sessionID != id else { return }
                    // Go can release the rejected session before the local send returns.
                    if let admission, admission.sessionID != self.rejectingSessionID { return }
                    admissionGeneration &+= 1
                    let generation = admissionGeneration
                    // Keep reading session-end messages while macOS and WebRTC prepare the offer.
                    let task = Task {
                        defer {
                            if admissionGeneration == generation { admission = nil }
                        }
                        do { try await self.receive(message) }
                        catch {
                            guard !Task.isCancelled else { return }
                            admissionError = error
                            signaling?.cancel()
                        }
                    }
                    admission = (id, task)
                case let .sessionEnded(id, _) where admission?.sessionID == id:
                    let task = admission?.task
                    let waitingForPermission = self.permissionWait?.sessionID == id
                    task?.cancel()
                    try await self.receive(message)
                    if waitingForPermission { await task?.value }
                    admission = nil
                default:
                    try await self.receive(message)
                }
            })
        }
        signaling = reader
        let result = await withTaskCancellationHandler {
            await reader.result
        } onCancel: {
            reader.cancel()
        }
        admission?.task.cancel()
        let waitingForPermission = permissionWait != nil
        await close()
        if waitingForPermission { await admission?.task.value }
        if let admissionError { throw admissionError }
        try result.get()
    }

    public func close() async {
        permissionWait?.cancelled = true
        permissionWait?.updates.finish()
        if let closeTask {
            await closeTask.value
            return
        }
        guard let session else { return }
        session.stopSendingSignaling()
        stopReceivingInput(on: session)
        let startup = captureStartup
        startup?.cancel()
        let task = Task {
            await inputTask?.value
            // A capture adapter can complete its start after cancellation.
            _ = await startup?.result
            await capture.stop()
            session.close()
            self.session = nil
            captureStartup = nil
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

    private var shouldWaitForScreenCheck: Bool {
        permissions.accessibility && screenCheck != nil
    }

    private func waitForScreenCheck(sessionID: String) async -> Bool {
        let (stream, updates) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        permissionWait = (sessionID, updates, false)
        defer { permissionWait = nil }
        var iterator = stream.makeAsyncIterator()
        while shouldWaitForScreenCheck {
            guard await iterator.next() != nil, permissionWait?.cancelled == false else { return false }
        }
        return !Task.isCancelled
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
        permissionWait?.updates.yield()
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
        guard current != permissions else { return }
        permissions = current
        permissionWait?.updates.yield()
    }
}
