import CoreGraphics
import Observation
import OSLog
import RemoteCore

public enum ControllerMouseEvent {
    case move
    case down(MouseButton, Int)
    case up(MouseButton, Int)
}

private struct PendingMouseMove {
    let point: CGPoint
    let isDrag: Bool
    // Keep the move between the reliable inputs that define its drag and modifier state.
    var precedingActions: Int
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
    private var pendingMove: PendingMouseMove?
    private var pendingHover: PendingMouseMove?
    private var orderedInput: ArraySlice<InputMessage.Action> = []
    private var inputRetry: Task<Void, Never>?
    private var keyboardSendBlockedAt: ContinuousClock.Instant?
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
            let move = PendingMouseMove(point: point, isDrag: !localButtons.isEmpty, precedingActions: orderedInput.count)
            if pendingMove?.isDrag == true, !move.isDrag {
                // Keep the drag before its release and coalesce any later hover for the next frame.
                pendingHover = move
            } else {
                pendingMove = move
                pendingHover = nil
            }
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
        pendingMove = nil
        pendingHover = nil
        localButtons.removeAll()
        // Match local key-ups with their captured key-downs after capture is toggled off.
        capturedKeys = capturedKeys.mapValues { _ in .suppressUntilKeyUp }
        discardPendingKeys()
        keyboardSendBlockedAt = nil
        enqueueOrderedInput(.releaseAll)
    }

    private func discardPendingKeys() {
        var skippedModifiers: Set<PhysicalKey> = []
        var heldButtons = sentButtons
        orderedInput = ArraySlice(orderedInput.filter { action in
            switch action {
            case .keyDown(_, true):
                return false
            case .keyDown, .keyUp:
                if let modifier = action.changedModifier {
                    skippedModifiers.formSymmetricDifference([modifier])
                }
                return false
            case let .down(button, _, _):
                return skippedModifiers.isEmpty && heldButtons.insert(button).inserted
            case let .up(button, _, _):
                return heldButtons.remove(button) != nil
            case .move, .echo:
                return false
            case .releaseAll:
                skippedModifiers.removeAll()
                heldButtons.removeAll()
                return true
            }
        })
    }

    private func enqueueOrderedInput(_ action: InputMessage.Action) {
        if !action.changesPointerContext {
            if pendingMove?.precedingActions == orderedInput.count { pendingMove?.precedingActions += 1 }
            if pendingHover?.precedingActions == orderedInput.count { pendingHover?.precedingActions += 1 }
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
        guard !orderedInput.isEmpty else { return }
        if let blockedAt = keyboardSendBlockedAt,
           blockedAt.duration(to: ContinuousClock.now) >= .milliseconds(250) {
            // Release capture instead of replaying keystrokes after a stalled channel.
            setKeyboardCapture(false)
            return
        }
        while pendingMove?.precedingActions != 0, let action = orderedInput.first,
              sendInput(action), !inputClosed {
            switch action {
            case .down(let button, _, _): sentButtons.insert(button)
            case .up(let button, _, _): sentButtons.remove(button)
            case .releaseAll: sentButtons.removeAll()
            default: break
            }
            orderedInput.removeFirst()
            pendingMove?.precedingActions -= 1
            pendingHover?.precedingActions -= 1
        }
        if orderedInput.isEmpty { orderedInput = [] }
        if orderedInput.contains(where: \.isKeyboardAction) {
            if keyboardSendBlockedAt == nil { keyboardSendBlockedAt = ContinuousClock.now }
        } else {
            keyboardSendBlockedAt = nil
        }
    }

    public func displayFrame() {
        flushOrderedInput()
        guard let pendingMove else { return }
        guard pendingMove.precedingActions == 0 else {
            // Backpressure ahead of the drag leaves only the most recent position pending.
            if let pendingHover {
                self.pendingMove = pendingHover
                self.pendingHover = nil
            }
            return
        }
        let sent = session?.peer.hasInputBufferCapacity == true && sendInput(.move(pendingMove.point))
        // A blocked move must yield to button and key transitions waiting behind it.
        guard sent || !orderedInput.isEmpty else { return }
        self.pendingMove = pendingHover
        pendingHover = nil
        flushOrderedInput()
    }

    private func sendInput(_ action: InputMessage.Action) -> Bool {
        guard let peer = session?.peer else { return false }
        guard !action.isKeyboardAction || peer.hasInputBufferCapacity else { return false }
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
        keyboardSendBlockedAt = nil
        pendingMove = nil
        pendingHover = nil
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
    var changesPointerContext: Bool {
        switch self {
        case .down, .up: true
        default: changedModifier != nil
        }
    }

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

    var isKeyboardAction: Bool {
        switch self {
        case .keyDown, .keyUp: true
        default: false
        }
    }
}
