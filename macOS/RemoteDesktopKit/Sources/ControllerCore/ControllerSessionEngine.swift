import AppKit
import ApplicationServices
import Observation
import OSLog
import RemoteCore

public enum ControllerMouseEvent {
    case move
    case down(MouseButton, Int)
    case up(MouseButton, Int)
}

@MainActor @Observable public final class ControllerSessionEngine {
    public private(set) var hosts: [Device] = []
    public var hostPermissionError: String? {
        guard case let .disconnected(reason) = state else { return nil }
        return switch reason {
        case .hostPermissionsMissing: "主机屏幕录制和辅助功能不可用。请检查两项授权，若屏幕录制已授权，请重启主机。"
        case .hostScreenRecordingMissing: "主机屏幕录制不可用。请检查屏幕录制授权，若已授权，请重启主机。"
        case .hostAccessibilityMissing: "主机缺少辅助功能权限。"
        default: nil
        }
    }
    private let accessibilityGranted: () -> Bool
    public var keyboardCaptureUnavailableReason: String? {
        accessibilityGranted() ? nil : "未授予辅助功能权限，键盘捕获不可用。"
    }
    private var pointerOverVideo = false
    private var currentCursor: NSCursor?
    @ObservationIgnored private var cursorImages = CursorImages()

    public var videoCursor: NSCursor? { pointerOverVideo ? currentCursor : nil }

    public func setPointerOverVideo(_ inside: Bool) { pointerOverVideo = inside }

    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "Signaling")
    public private(set) var state = SessionState.idle
    public var name: String
    private let installationID: String
    private let makePeer: MakeControllerPeer
    private let makeConnection: (String) -> (any SignalingConnection)?
    private var address: String?
    private var connectionTask: Task<Void, Never>?
    private var socket: (any SignalingConnection)?
    private var selectedHostID: String?
    private var session: SignalingSession?
    private var inputClosed = true
    private var pendingMove: CGPoint?
    private var orderedInput: ArraySlice<InputMessage.Action> = []
    private var inputRetry: Task<Void, Never>?
    private var inputSendBlockedAt: ContinuousClock.Instant?
    private var localButtons: Set<MouseButton> = []
    private var sentButtons: Set<MouseButton> = []
    private var nextInputID: UInt64 = 1
    private let keyboard: any KeyboardEventTap
    private var keyboardChannelOpen = false
    private var windowFocused = false
    private var captureRequested = false
    private enum CapturedKey { case forwarded, suppressUntilKeyUp }
    private var capturedKeys: [PhysicalKey: CapturedKey] = [:]
    public private(set) var keyboardCaptureAvailable = false
    public var keyboardCaptureActive: Bool { keyboardCaptureAvailable && captureRequested }

    public func setSessionWindowFocused(_ focused: Bool) {
        guard windowFocused != focused else { return }
        windowFocused = focused
        if focused {
            startKeyboardTap()
        } else {
            stopKeyboardTap()
            releaseInput()
        }
    }

    public func setKeyboardCapture(_ enabled: Bool) {
        guard enabled != captureRequested, !enabled || keyboardCaptureAvailable else { return }
        captureRequested = enabled
        if !enabled { releaseInput() }
    }

    private func startKeyboardTap() {
        guard windowFocused, keyboardChannelOpen, !keyboardCaptureAvailable, accessibilityGranted() else { return }
        keyboardCaptureAvailable = keyboard.start(
            receiving: { [weak self] event in self?.receiveKey(event) ?? false },
            interrupted: { [weak self] in
                guard let self else { return }
                setKeyboardCapture(false)
                stopKeyboardTap()
                startKeyboardTap()
            }
        )
    }

    private func stopKeyboardTap() {
        keyboardCaptureAvailable = false
        capturedKeys.removeAll()
        keyboard.stop()
    }

    private func receiveKey(_ event: ControllerKeyEvent) -> Bool {
        guard keyboardCaptureAvailable else { return false }
        guard let key = event.key else { return keyboardCaptureActive }
        if !event.isDown {
            guard let captured = capturedKeys.removeValue(forKey: key) else { return false }
            if captured == .forwarded { enqueueOrderedInput(.keyUp(key)) }
            return true
        }
        if key.code == "Escape", event.hasCaptureShortcutModifiers {
            if !event.isRepeat, capturedKeys[key] == nil {
                capturedKeys[key] = .suppressUntilKeyUp
                setKeyboardCapture(!captureRequested)
            }
            return true
        }
        if let captured = capturedKeys[key] {
            if captured == .forwarded, event.isRepeat {
                enqueueOrderedInput(.keyDown(key, repeatKey: true))
            }
            return true
        }

        guard keyboardCaptureActive else { return false }
        if !event.isRepeat {
            capturedKeys[key] = .forwarded
            enqueueOrderedInput(.keyDown(key))
        }
        return true
    }

    public func mouse(_ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect) {
        guard !inputClosed, position.x.isFinite, position.y.isFinite,
              picture.width.isFinite, picture.height.isFinite, picture.width > 0, picture.height > 0,
              picture.minX.isFinite, picture.minY.isFinite else { return }
        if !picture.contains(position) {
            guard case .up(let button, _) = event, localButtons.contains(button) else { return }
        }
        let point = CGPoint(x: min(1, max(0, (position.x - picture.minX) / picture.width)),
                            y: min(1, max(0, (position.y - picture.minY) / picture.height)))
        switch event {
        case .move:
            pendingMove = point
        case .down(let button, let count):
            guard count > 0, localButtons.insert(button).inserted else { return }
            enqueueOrderedInput(.down(button, count, point))
        case .up(let button, let count):
            guard localButtons.remove(button) != nil else { return }
            enqueueOrderedInput(.up(button, max(1, count), point))
        }
    }

    public func releaseInput() {
        guard !inputClosed else { return }
        localButtons.removeAll()
        // Match local key-ups with their captured key-downs after capture is toggled off.
        capturedKeys = capturedKeys.mapValues { _ in .suppressUntilKeyUp }
        keepMouseInputForRelease()
        inputSendBlockedAt = nil
        enqueueOrderedInput(.releaseAll)
    }

    private func keepMouseInputForRelease() {
        var skippedModifiers: Set<PhysicalKey> = []
        var originalButtons = sentButtons
        var retainedButtons = sentButtons
        var retainedMove: CGPoint?
        var retained: ArraySlice<InputMessage.Action> = []
        for action in orderedInput {
            switch action {
            case .move(let point):
                // A position depends on the buttons and modifiers held when it was recorded.
                if skippedModifiers.isEmpty, originalButtons == retainedButtons {
                    retainedMove = point
                }
                continue
            case .keyDown(_, true), .echo:
                continue
            case .keyDown, .keyUp:
                if let modifier = action.changedModifier {
                    skippedModifiers.formSymmetricDifference([modifier])
                }
                continue
            case let .down(button, _, _):
                originalButtons.insert(button)
                guard skippedModifiers.isEmpty, retainedButtons.insert(button).inserted else { continue }
            case let .up(button, _, _):
                originalButtons.remove(button)
                guard retainedButtons.remove(button) != nil else { continue }
            case .releaseAll:
                skippedModifiers.removeAll()
                originalButtons.removeAll()
                retainedButtons.removeAll()
            }
            if let point = retainedMove {
                retained.append(.move(point))
                retainedMove = nil
            }
            retained.append(action)
        }
        if pendingMove == nil || !skippedModifiers.isEmpty || originalButtons != retainedButtons {
            pendingMove = retainedMove
        }
        orderedInput = retained
    }

    private func enqueueOrderedInput(_ action: InputMessage.Action) {
        if let pendingMove {
            orderedInput.append(.move(pendingMove))
            self.pendingMove = nil
        }
        orderedInput.append(action)
        flushOrderedInput()
        guard !orderedInput.isEmpty, inputRetry == nil else { return }
        // Losing focus can pause the display link while a release is still pending.
        inputRetry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self else { return }
                flushOrderedInput()
                if orderedInput.isEmpty {
                    inputRetry = nil
                    return
                }
            }
        }
    }

    private func flushOrderedInput() {
        while let action = orderedInput.first {
            let sent = sendInput(action)
            guard !inputClosed else { return }
            guard sent else {
                guard keyboardCaptureActive else { return }
                let now = ContinuousClock.now
                let blockedAt = inputSendBlockedAt ?? now
                inputSendBlockedAt = blockedAt
                if blockedAt.duration(to: now) >= .milliseconds(250) {
                    // Cancel the unsent suffix and release the keys and buttons already sent.
                    orderedInput = []
                    pendingMove = nil
                    setKeyboardCapture(false)
                }
                return
            }
            inputSendBlockedAt = nil
            switch action {
            case .down(let button, _, _): sentButtons.insert(button)
            case .up(let button, _, _): sentButtons.remove(button)
            case .releaseAll: sentButtons.removeAll()
            default: break
            }
            orderedInput.removeFirst()
        }
        orderedInput = []
    }

    public func displayFrame() {
        flushOrderedInput()
        guard orderedInput.isEmpty, let pendingMove, session?.peer.hasInputBufferCapacity == true else { return }
        if sendInput(.move(pendingMove)) { self.pendingMove = nil }
    }

    private func sendInput(_ action: InputMessage.Action) -> Bool {
        guard let peer = session?.peer else { return false }
        guard peer.sendInput(InputMessage(nextInputID, action)) else { return false }
        nextInputID += 1
        return true
    }

    private func clearInput() {
        inputClosed = true
        keyboardChannelOpen = false
        captureRequested = false
        stopKeyboardTap()
        inputRetry?.cancel()
        inputRetry = nil
        inputSendBlockedAt = nil
        pendingMove = nil
        orderedInput = []
        localButtons.removeAll()
        sentButtons.removeAll()
    }

    public init(
        name: String, installationID: String, makePeer: @escaping MakeControllerPeer,
        accessibilityGranted: @escaping () -> Bool = { AXIsProcessTrusted() },
        makeConnection: @escaping (String) -> (any SignalingConnection)? = SignalingSocket.init(serverAddress:),
        keyboard: any KeyboardEventTap = QuartzKeyboardEventTap()
    ) {
        self.accessibilityGranted = accessibilityGranted
        self.name = name
        self.installationID = installationID
        self.makePeer = makePeer
        self.makeConnection = makeConnection
        self.keyboard = keyboard
    }

    public func connect(to address: String) {
        guard self.address != address else { return }
        self.address = address
        hosts = []
        socket = nil
        if state.active { state = .disconnected(.controllerDisconnected) }
        clearSession()
        let previous = connectionTask
        previous?.cancel()
        connectionTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            defer {
                if state.active { state = .disconnected(.networkInterrupted) }
                clearSession()
                hosts = []
                socket = nil
                // A replacement already stored its own address before cancelling this task.
                if !Task.isCancelled { self.address = nil }
            }
            guard let connection = makeConnection(address) else { return }
            socket = connection
            do {
                try await connection.run(registering: {
                    try await connection.send(ControllerSignaling.registration(name: self.name, installationID: self.installationID))
                }, receiving: { message in
                    try await self.receive(message, from: connection)
                })
            } catch {
                if !Task.isCancelled {
                    logger.error("控制端信令失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func requestSession(with host: Device) async throws -> Bool {
        guard let socket, host.role == .host, host.online else { return false }
        if let selectedHostID { return state.active && selectedHostID == host.installationID }
        state = .connecting
        selectedHostID = host.installationID
        do {
            try await socket.send(SignalingMessage(.sessionRequest(hostInstallationID: host.installationID)))
            return self.socket === socket
        } catch {
            if self.socket === socket {
                state = .disconnected(.networkInterrupted)
                selectedHostID = nil
                logger.error("控制端会话请求失败：\(error.localizedDescription)")
            }
            throw error
        }
    }

    private func receive(_ message: SignalingMessage, from connection: any SignalingConnection) async throws {
        guard socket === connection else { return }
        switch message.payload {
        case let .deviceList(devices):
            hosts = devices.filter { $0.role == .host && $0.online }
        case let .sessionStarted(id, iceServers, _) where selectedHostID != nil && session == nil:
            guard state.active else {
                clearSession()
                try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .peerEnded)))
                return
            }
            do {
                let peer = try makePeer(iceServers, .h264)
                let current = SignalingSession(id: id, peer: peer)
                session = current
                inputClosed = false
                peer.onInput = { [weak self, weak current] event in
                    guard let self, let current, self.session === current else { return }
                    switch event {
                    case .opened where !inputClosed:
                        keyboardChannelOpen = true
                        startKeyboardTap()
                    case .closed:
                        clearInput()
                    default:
                        break
                    }
                }
                peer.onCursor = { [weak self, weak current] shape in
                    guard let self, let current, self.session === current else { return }
                    if let cursor = cursorImages.cursor(for: shape) { currentCursor = cursor }
                }
                peer.onPathChange = { [weak self, weak current] path in
                    guard let self, let current, self.session === current else { return }
                    switch path {
                    case .direct: self.state = .direct
                    case .connecting: self.state = .connecting
                    case .failed: await self.end(.networkInterrupted)
                    }
                }
            } catch {
                clearSession()
                state = .disconnected(.networkInterrupted)
                try await connection.send(SignalingMessage(.sessionEnded(sessionID: id, reason: .networkInterrupted)))
            }
        case let .sessionRejected(reason) where session == nil && selectedHostID != nil:
            if state.active { state = .disconnected(reason) }
            clearSession()
        case let .offer(id, sdp) where session?.id == id:
            session?.receiveDescription(sdp, type: .offer, send: connection.send) { [weak self] in
                await self?.end(.networkInterrupted)
            }
        case let .iceCandidate(id, candidate) where session?.id == id:
            session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, reason) where session?.id == id:
            state = .disconnected(reason)
            clearSession()
        default:
            break
        }
    }

    public func disconnect() async { await end(.peerEnded) }

    private func end(_ reason: DisconnectReason) async {
        guard state.active else { return }
        state = .disconnected(reason)
        // While a request is pending, its reply supplies the session ID to end.
        guard let id = session?.id else { return }
        clearSession()
        try? await socket?.send(SignalingMessage(.sessionEnded(sessionID: id, reason: reason)))
    }

    private func clearSession() {
        currentCursor = nil
        cursorImages = CursorImages()
        clearInput()
        session?.peer.onInput = nil
        session?.close()
        session = nil
        selectedHostID = nil
    }
}

private extension InputMessage.Action {
    var changedModifier: PhysicalKey? {
        switch self {
        case .keyDown(_, true):
            nil
        case let .keyDown(key, _), let .keyUp(key):
            KeyboardModifier.matching(key) == nil ? nil : key
        default:
            nil
        }
    }
}

@MainActor private struct CursorImages {
    private var images: [String: NSImage] = [:]

    mutating func cursor(for shape: CursorShape) -> NSCursor? {
        if images[shape.hash] == nil, let bytes = shape.image {
            images[shape.hash] = NSImage(data: bytes)
        }
        guard let image = images[shape.hash] else { return nil }
        return NSCursor(image: image, hotSpot: NSPoint(x: shape.hotSpotX, y: shape.hotSpotY))
    }
}
