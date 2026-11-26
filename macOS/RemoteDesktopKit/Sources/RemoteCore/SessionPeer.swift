import CoreVideo

package let inputChannelLabel = "input"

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
    var onConnectionChange: ((SessionState) -> Void)? { get set }
    var localCandidates: AsyncStream<ICECandidate> { get }
    func addSharedDisplayTrack() throws -> any SharedDisplayVideoSink
    func createDataChannel(label: String) throws
    func makeOffer() async throws -> String
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws
    func makeAnswer() async throws -> String
    func addRemoteCandidate(_ candidate: ICECandidate) async throws
    func close()
}

public typealias MakeSessionPeer = @MainActor ([ICEServer], VideoCodec) throws -> any SessionPeer
public typealias SendSignalingMessage = @MainActor (SignalingMessage) async throws -> Void

@MainActor package final class SignalingSession {
    package let id: String
    package let peer: any SessionPeer
    private var pendingCandidates: [ICECandidate]? = []
    private var candidateSender: Task<Void, Error>?

    private var negotiation: Task<Void, Never>?
    private var closed = false
    private let failed: @MainActor () async -> Void

    // SDP and candidates stay ordered while session termination can interrupt either.
    package func enqueue(_ work: @escaping @MainActor () async throws -> Void) {
        let previous = negotiation
        negotiation = Task {
            await previous?.value
            guard !closed else { return }
            do { try await work() }
            catch { if !closed { await failed() } }
        }
    }

    package init(id: String, peer: any SessionPeer, changed: @escaping (SessionState) -> Void,
                 failed: @escaping @MainActor () async -> Void) {
        self.id = id
        self.peer = peer
        self.failed = failed
        peer.onConnectionChange = { [weak self] state in
            guard let self, !self.closed else { return }
            if case .disconnected = state {
                Task {
                    guard !self.closed else { return }
                    await failed()
                }
            } else {
                changed(state)
            }
        }
    }

    package func announce(_ sdp: String, type: SessionDescriptionType, send: @escaping SendSignalingMessage) async throws {
        guard !closed else { return }
        let payload: SignalingMessage.Payload = switch type {
        case .offer: .offer(sessionID: id, sdp: sdp)
        case .answer: .answer(sessionID: id, sdp: sdp)
        }
        try await send(SignalingMessage(payload))

        // The peer buffers local candidates while its SDP is in flight.
        guard !closed else { return }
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
        guard !closed else { return false }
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
        closed = true
        negotiation?.cancel()
        negotiation = nil
        peer.onConnectionChange = nil
        candidateSender?.cancel()
        peer.close()
    }
}
