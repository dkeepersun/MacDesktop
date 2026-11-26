import CoreVideo
import Foundation

package let inputChannelLabel = "input"

public enum InputChannelEvent: Sendable {
    case message(InputMessage)
    case closed
}

package enum InputChannelMessage {
    case input(InputMessage)
    case cursor(CursorShape)
}

package struct InputChannelReceiver {
    private var cursorReceiver = CursorShapeReceiver()

    package init() {}

    package mutating func receive(_ data: Data) -> InputChannelMessage? {
        if let message = try? JSONDecoder().decode(InputMessage.self, from: data) {
            return .input(message)
        }
        return cursorReceiver.receive(data).map(InputChannelMessage.cursor)
    }
}

public enum VideoCodec: Sendable {
    case h264
}

public enum SessionDescriptionType: Sendable {
    case offer
    case answer
}

public protocol SharedDisplayVideoSink: AnyObject, Sendable {
    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64)
}

@MainActor public protocol SessionPeer: AnyObject {
    var localCandidates: AsyncStream<ICECandidate> { get }
    var onInput: ((InputChannelEvent) -> Void)? { get set }
    var canSendMouseMove: Bool { get }
    func sendInput(_ message: InputMessage) -> Bool
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws
    func makeAnswer() async throws -> String
    func addRemoteCandidate(_ candidate: ICECandidate) async throws
    func close()
}

@MainActor public protocol HostSessionPeer: SessionPeer {
    func addSharedDisplayTrack() throws -> any SharedDisplayVideoSink
    func createDataChannel(label: String) throws
    func makeOffer() async throws -> String
    func sendCursor(_ shape: CursorShape) async -> Bool
}

@MainActor public protocol ControllerSessionPeer: SessionPeer {
    var onCursor: ((CursorShape) -> Void)? { get set }
}

public typealias MakeHostPeer = @MainActor ([ICEServer], VideoCodec) throws -> any HostSessionPeer
public typealias MakeControllerPeer = @MainActor ([ICEServer], VideoCodec) throws -> any ControllerSessionPeer
public typealias SendSignalingMessage = @MainActor (SignalingMessage) async throws -> Void

@MainActor package final class SignalingSession {
    package let id: String
    package let peer: any SessionPeer
    private var pendingCandidates: [ICECandidate]? = []
    private var candidateSender: Task<Void, Error>?

    package init(id: String, peer: any SessionPeer) {
        self.id = id
        self.peer = peer
    }

    package func announce(_ sdp: String, type: SessionDescriptionType, send: @escaping SendSignalingMessage) async throws {
        let payload: SignalingMessage.Payload = switch type {
        case .offer: .offer(sessionID: id, sdp: sdp)
        case .answer: .answer(sessionID: id, sdp: sdp)
        }
        try await send(SignalingMessage(payload))

        // The peer buffers local candidates while its SDP is in flight.
        candidateSender = Task { [id, candidates = peer.localCandidates] in
            for await candidate in candidates {
                try Task.checkCancellation()
                try await send(SignalingMessage(.iceCandidate(sessionID: id, candidate: candidate)))
            }
        }
    }

    @discardableResult
    package func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws -> Bool {
        guard pendingCandidates != nil else { return false }
        try await peer.setRemoteDescription(sdp, type: type)
        let candidates = pendingCandidates ?? []
        pendingCandidates = nil
        for candidate in candidates {
            try await peer.addRemoteCandidate(candidate)
        }
        return true
    }

    package func addRemoteCandidate(_ candidate: ICECandidate) async throws {
        if pendingCandidates != nil {
            pendingCandidates?.append(candidate)
        } else {
            try await peer.addRemoteCandidate(candidate)
        }
    }

    package func close() {
        candidateSender?.cancel()
        peer.close()
    }
}
