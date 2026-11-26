import CoreGraphics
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
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "Signaling")
    private let name: String
    private let installationID: String
    private let makePeer: MakeSessionPeer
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
        guard windowFocused, keyboardChannelOpen, !keyboardCaptureAvailable else { return }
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
        name: String, installationID: String, makePeer: @escaping MakeSessionPeer,
        makeConnection: @escaping (String) -> (any SignalingConnection)? = SignalingSocket.init(serverAddress:),
        keyboard: any KeyboardEventTap = QuartzKeyboardEventTap()
    ) {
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
        let previous = connectionTask
        previous?.cancel()
        connectionTask = Task {
            await previous?.value
            guard !Task.isCancelled, let connection = makeConnection(address) else { return }
            socket = connection
            defer {
                clearSession()
                hosts = []
                socket = nil
            }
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
        if let selectedHostID { return selectedHostID == host.installationID }
        selectedHostID = host.installationID
        do {
            try await socket.send(SignalingMessage(.sessionRequest(hostInstallationID: host.installationID)))
            return self.socket === socket
        } catch {
            if self.socket === socket {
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
        case let .sessionStarted(id, iceServers) where selectedHostID != nil && session == nil:
            let session = SignalingSession(id: id, peer: try makePeer(iceServers, .h264))
            self.session = session
            inputClosed = false
            session.peer.onInput = { [weak self, weak session] event in
                guard let self, let session, self.session === session else { return }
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
        case .sessionRejected where session == nil:
            selectedHostID = nil
        case let .offer(id, sdp) where session?.id == id:
            guard let session, try await session.setRemoteDescription(sdp, type: .offer) else { return }
            let answer = try await session.peer.makeAnswer()
            try await session.announce(answer, type: .answer, send: connection.send)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, _) where session?.id == id:
            clearSession()
        default:
            break
        }
    }

    private func clearSession() {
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
