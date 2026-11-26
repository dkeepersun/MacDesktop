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
    private var pressed: Set<MouseButton> = []
    private var nextInputID: UInt64 = 1

    public func mouse(_ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect) {
        guard !inputClosed, position.x.isFinite, position.y.isFinite,
              picture.width.isFinite, picture.height.isFinite, picture.width > 0, picture.height > 0,
              picture.minX.isFinite, picture.minY.isFinite else { return }
        if !picture.contains(position) {
            guard case .up(let button, _) = event, pressed.contains(button) else { return }
        }
        let point = CGPoint(x: min(1, max(0, (position.x - picture.minX) / picture.width)),
                            y: min(1, max(0, (position.y - picture.minY) / picture.height)))
        switch event {
        case .move:
            pendingMove = point
        case .down(let button, let count):
            guard count > 0, pressed.insert(button).inserted else { return }
            sendButton(.down(button, count, point))
        case .up(let button, let count):
            guard pressed.remove(button) != nil else { return }
            sendButton(.up(button, max(1, count), point))
        }
    }

    private func sendButton(_ action: InputMessage.Action) {
        if let pendingMove {
            // Preserve the last position before the button transition.
            orderedInput.append(.move(pendingMove))
            self.pendingMove = nil
        }
        enqueueOrderedInput(action)
    }

    public func releaseInput() {
        guard !inputClosed else { return }
        pendingMove = nil
        pressed.removeAll()
        enqueueOrderedInput(.releaseAll)
    }

    private func enqueueOrderedInput(_ action: InputMessage.Action) {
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
        while let action = orderedInput.first, sendInput(action), !inputClosed {
            orderedInput.removeFirst()
        }
        if orderedInput.isEmpty { orderedInput = [] }
    }

    public func displayFrame() {
        flushOrderedInput()
        guard orderedInput.isEmpty, let point = pendingMove,
              session?.peer.canSendMouseMove == true, sendInput(.move(point)) else { return }
        pendingMove = nil
    }

    private func sendInput(_ action: InputMessage.Action) -> Bool {
        guard let peer = session?.peer else { return false }
        guard peer.sendInput(InputMessage(nextInputID, action)) else { return false }
        nextInputID += 1
        return true
    }

    private func clearInput() {
        inputClosed = true
        inputRetry?.cancel()
        inputRetry = nil
        pendingMove = nil
        orderedInput = []
        pressed.removeAll()
    }

    public init(
        name: String, installationID: String, makePeer: @escaping MakeControllerPeer,
        accessibilityGranted: @escaping () -> Bool = { AXIsProcessTrusted() },
        makeConnection: @escaping (String) -> (any SignalingConnection)? = SignalingSocket.init(serverAddress:)
    ) {
        self.accessibilityGranted = accessibilityGranted
        self.name = name
        self.installationID = installationID
        self.makePeer = makePeer
        self.makeConnection = makeConnection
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
        guard let socket, host.role == .host, host.online,
              hosts.contains(where: { $0.installationID == host.installationID && $0.online }) else { return false }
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
            hosts = devices.filter { $0.role == .host }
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
                    if case .closed = event { clearInput() }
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
