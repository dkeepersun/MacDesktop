import AppKit
import Observation
import OSLog
import RemoteCore

@MainActor @Observable public final class ControllerSessionEngine {
    public private(set) var hosts: [Device] = []
    private var pointerOverVideo = false
    private var currentCursor: NSCursor?
    @ObservationIgnored private var cursorImages = CursorImages()

    public var videoCursor: NSCursor? { pointerOverVideo ? currentCursor : nil }

    public func setPointerOverVideo(_ inside: Bool) { pointerOverVideo = inside }

    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "Signaling")
    private let name: String
    private let installationID: String
    private let makePeer: MakeControllerPeer
    private let makeConnection: (String) -> (any SignalingConnection)?
    private var address: String?
    private var connectionTask: Task<Void, Never>?
    private var socket: (any SignalingConnection)?
    private var selectedHostID: String?
    private var session: SignalingSession?

    public init(
        name: String, installationID: String, makePeer: @escaping MakeControllerPeer,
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
            let active = SignalingSession(id: id, peer: peer)
            session = active
            peer.onCursor = { [weak self, weak active] shape in
                guard let self, let active, session === active else { return }
                if let cursor = cursorImages.cursor(for: shape) { currentCursor = cursor }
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
        currentCursor = nil
        cursorImages = CursorImages()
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
