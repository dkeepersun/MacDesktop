import ApplicationServices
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
    public private(set) var hostPermissionError: String?
    private let accessibilityGranted: () -> Bool
    public var keyboardCaptureUnavailableReason: String? {
        accessibilityGranted() ? nil : "未授予辅助功能权限，键盘捕获不可用。"
    }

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
        name: String, installationID: String, makePeer: @escaping MakeSessionPeer,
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
        hostPermissionError = nil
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
                if case .closed = event { clearInput() }
            }
        case .sessionRejected where session == nil:
            selectedHostID = nil
        case let .offer(id, sdp) where session?.id == id:
            guard let session, try await session.setRemoteDescription(sdp, type: .offer) else { return }
            let answer = try await session.peer.makeAnswer()
            try await session.announce(answer, type: .answer, send: connection.send)
        case let .iceCandidate(id, candidate) where session?.id == id:
            try await session?.addRemoteCandidate(candidate)
        case let .sessionEnded(id, reason) where session?.id == id:
            hostPermissionError = switch reason {
            case .hostPermissionsMissing: "主机屏幕录制和辅助功能不可用。请检查两项授权，若屏幕录制已授权，请重启主机。"
            case .hostScreenRecordingMissing: "主机屏幕录制不可用。请检查屏幕录制授权，若已授权，请重启主机。"
            case .hostAccessibilityMissing: "主机缺少辅助功能权限。"
            default: nil
            }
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
