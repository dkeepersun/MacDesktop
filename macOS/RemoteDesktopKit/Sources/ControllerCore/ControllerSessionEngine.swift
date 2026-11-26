import Foundation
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
    private var releaseRetry: Task<Void, Never>?
    private var pressed: Set<MouseButton> = []
    private var nextID: UInt64 = 1

    public func mouse(_ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect) {
        guard !inputClosed, releaseRetry == nil else { return }
        guard picture.width > 0, picture.height > 0 else { return }
        if !picture.contains(position) {
            guard case .up(let button, _) = event, pressed.contains(button) else { return }
        }
        let point = CGPoint(x: min(1, max(0, (position.x - picture.minX) / picture.width)),
                            y: min(1, max(0, (position.y - picture.minY) / picture.height)))
        switch event {
        case .move:
            pendingMove = point
        case .down(let button, let count):
            pressed.insert(button)
            sendButton(.down(button, count, point))
        case .up(let button, let count):
            guard pressed.remove(button) != nil else { return }
            sendButton(.up(button, count, point))
        }
    }

    private func sendButton(_ action: InputMessage.Action) {
        // A button carries its own position. Never replay an older congested move after it.
        if session?.peer.canSendMouseMove != true { pendingMove = nil }
        if !flushMove() || !send(action) { recoverRelease() }
    }

    private func flushMove() -> Bool {
        guard let point = pendingMove else { return true }
        pendingMove = nil
        return send(.move(point))
    }

    public func displayFrame() {
        guard pendingMove != nil, session?.peer.canSendMouseMove == true else { return }
        if !flushMove() { recoverRelease() }
    }

    public func releaseInput() {
        guard !inputClosed, releaseRetry == nil else { return }
        let hasInput = !pressed.isEmpty || pendingMove != nil
        discardInput()
        if !send(.releaseAll), hasInput { recoverRelease() }
    }

    // The display link can pause when the window loses focus.
    private func recoverRelease() {
        discardInput()
        releaseRetry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if send(.releaseAll) {
                    releaseRetry = nil
                    return
                }
            }
        }
    }

    @discardableResult private func send(_ action: InputMessage.Action) -> Bool {
        guard let session, session.peer.sendInput(InputMessage(nextID, action)) else { return false }
        nextID += 1
        return true
    }

    public init(
        name: String, installationID: String, makePeer: @escaping MakeSessionPeer,
        makeConnection: @escaping (String) -> (any SignalingConnection)? = SignalingSocket.init(serverAddress:)
    ) {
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
            let peer = try makePeer(iceServers, .h264)
            inputClosed = false
            session = SignalingSession(id: id, peer: peer)
            peer.onInput = { [weak self] event in
                if case .closed = event { self?.clearInput() }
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

    private func discardInput() {
        pendingMove = nil
        pressed.removeAll()
    }

    private func clearInput() {
        inputClosed = true
        releaseRetry?.cancel()
        releaseRetry = nil
        discardInput()
    }

    private func clearSession() {
        clearInput()
        session?.peer.onInput = nil
        session?.close()
        session = nil
        selectedHostID = nil
    }
}
