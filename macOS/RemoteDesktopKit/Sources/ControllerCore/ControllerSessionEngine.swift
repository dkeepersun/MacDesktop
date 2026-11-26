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
    private var pending: [InputMessage.Action] = []
    private var releaseRetry: Task<Void, Never>?
    private var pressed: Set<MouseButton> = []
    private var nextID: UInt64 = 1

    public func mouse(_ event: ControllerMouseEvent, at position: CGPoint, in picture: CGRect) {
        guard !inputClosed, releaseRetry == nil else { return }
        guard picture.contains(position), picture.width > 0, picture.height > 0 else {
            if case .up(let button, _) = event, pressed.contains(button) { releaseInput() }
            return
        }
        let point = CGPoint(x: (position.x - picture.minX) / picture.width,
                            y: (position.y - picture.minY) / picture.height)
        switch event {
        case .move:
            if case .move = pending.last { pending.removeLast() }
            pending.append(.move(point))
        case .down(let button, let count):
            pressed.insert(button)
            enqueueButton(.down(button, count, point))
        case .up(let button, let count):
            guard pressed.remove(button) != nil else { return }
            enqueueButton(.up(button, count, point))
        }
    }

    private func enqueueButton(_ action: InputMessage.Action) {
        if pending.isEmpty {
            if !send(action) { recoverRelease() }
        } else {
            pending.append(action)
        }
    }

    public func displayFrame() {
        guard !pending.isEmpty else { return }
        var delivered = 0
        var moved = false
        for action in pending {
            if case .move = action {
                if moved { break }
                moved = true
            }
            guard send(action) else {
                recoverRelease()
                return
            }
            delivered += 1
        }
        pending.removeFirst(delivered)
    }

    public func releaseInput() {
        guard !inputClosed, releaseRetry == nil else { return }
        let hasInput = !pressed.isEmpty || !pending.isEmpty
        pending.removeAll()
        pressed.removeAll()
        if !send(.releaseAll), hasInput { recoverRelease() }
    }

    // The display link can pause when the window loses focus.
    private func recoverRelease() {
        pending.removeAll()
        pressed.removeAll()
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

    private func clearInput() {
        inputClosed = true
        releaseRetry?.cancel()
        releaseRetry = nil
        pending.removeAll()
        pressed.removeAll()
    }

    private func clearSession() {
        clearInput()
        session?.peer.onInput = nil
        session?.close()
        session = nil
        selectedHostID = nil
    }
}
