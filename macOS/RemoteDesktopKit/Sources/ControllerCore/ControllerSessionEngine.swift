import Foundation
import Observation
import OSLog
import RemoteCore

@MainActor @Observable public final class ControllerSessionEngine {
    public private(set) var hosts: [Device] = []
    private var pointerInsideVideo = false
    private let cursorDisplay: any CursorDisplay
    private var currentShape: CursorShape?
    private var cursorImages: [String: ApplyCursorImage] = [:]

    public func setPointerInsideVideo(_ inside: Bool) {
        pointerInsideVideo = inside
        updateCursor()
    }

    private func apply(_ shape: CursorShape) {
        if cursorImages[shape.hash] == nil, let data = shape.image,
           CursorShape.imageHash(data) == shape.hash {
            cursorImages[shape.hash] = cursorDisplay.prepareImage(data)
        }
        currentShape = shape.reference
        updateCursor()
    }

    private func updateCursor() {
        guard pointerInsideVideo, let shape = currentShape, let apply = cursorImages[shape.hash] else {
            cursorDisplay.restoreDefault()
            return
        }
        apply(CGPoint(x: shape.hotSpotX, y: shape.hotSpotY))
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

    public init(
        name: String, installationID: String, makePeer: @escaping MakeSessionPeer,
        cursorDisplay: any CursorDisplay = SessionCursorDisplay(),
        makeConnection: @escaping (String) -> (any SignalingConnection)? = SignalingSocket.init(serverAddress:)
    ) {
        self.cursorDisplay = cursorDisplay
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
            let session = SignalingSession(id: id, peer: try makePeer(iceServers, .h264))
            self.session = session
            session.peer.onCursorShape = { [weak self, weak session] shape in
                guard let self, let session, self.session === session else { return }
                self.apply(shape)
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
        session?.peer.onCursorShape = nil
        cursorImages.removeAll()
        currentShape = nil
        cursorDisplay.restoreDefault()
        session?.close()
        session = nil
        selectedHostID = nil
    }
}
