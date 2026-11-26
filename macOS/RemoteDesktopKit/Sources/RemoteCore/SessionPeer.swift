import CoreVideo
import Foundation

package let inputChannelLabel = "input"

public enum InputChannelEvent: Sendable {
    case opened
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
    var onPathChange: PeerPathHandler? { get set }
    var localCandidates: AsyncStream<ICECandidate> { get }
    var onInput: ((InputChannelEvent) -> Void)? { get set }
    var hasInputBufferCapacity: Bool { get }
    func sendInput(_ message: InputMessage) -> Bool
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws
    func makeAnswer() async throws -> String
    func addRemoteCandidate(_ candidate: ICECandidate) async throws
    func readStatistics() async -> PeerStatistics
    func close()
}

@MainActor public protocol HostSessionPeer: SessionPeer {
    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink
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
    private let remoteCandidates = AsyncStream.makeStream(of: ICECandidate.self)
    private var closed = false
    private var candidateSender: Task<Void, Error>?
    private var negotiation: Task<Void, Never>?
    private var pathRefresh: Task<Void, Never>?
    private var pathRevision: UInt64 = 0

    package init(id: String, peer: any SessionPeer) {
        self.id = id
        self.peer = peer
    }

    package func observePath(_ handler: @escaping PeerPathHandler) {
        peer.onPathChange = { [weak self] path in
            guard let self, !closed else { return }
            pathRevision &+= 1
            await handler(path)
        }
    }

    package func announce(_ sdp: String, type: SessionDescriptionType, send: @escaping SendSignalingMessage) async throws {
        guard !closed, !Task.isCancelled else { return }
        let payload: SignalingMessage.Payload = switch type {
        case .offer: .offer(sessionID: id, sdp: sdp)
        case .answer: .answer(sessionID: id, sdp: sdp)
        }
        try await send(SignalingMessage(payload))
        guard !closed, !Task.isCancelled else { return }

        // The peer buffers local candidates while its SDP is in flight.
        candidateSender = Task { [id, candidates = peer.localCandidates] in
            for await candidate in candidates {
                try Task.checkCancellation()
                try await send(SignalingMessage(.iceCandidate(sessionID: id, candidate: candidate)))
            }
        }
    }

    package func receiveDescription(
        _ sdp: String, type: SessionDescriptionType, send: @escaping SendSignalingMessage,
        onFailure: @escaping @MainActor () async -> Void
    ) {
        guard negotiation == nil else { return }
        negotiation = Task {
            do {
                try Task.checkCancellation()
                try await peer.setRemoteDescription(sdp, type: type)
                if type == .offer {
                    try Task.checkCancellation()
                    let answer = try await peer.makeAnswer()
                    try Task.checkCancellation()
                    try await announce(answer, type: .answer, send: send)
                }
                for await candidate in remoteCandidates.stream {
                    try Task.checkCancellation()
                    try await peer.addRemoteCandidate(candidate)
                    if !closed, ICECandidateType(sdp: candidate.candidate) == .relay {
                        refreshPathAfterRemoteRelayCandidate()
                    }
                }
            } catch {
                guard !closed else { return }
                // Teardown must not cancel the task sending the failure to the other peer.
                negotiation = nil
                await onFailure()
            }
        }
    }

    package func addRemoteCandidate(_ candidate: ICECandidate) {
        remoteCandidates.continuation.yield(candidate)
    }

    private func refreshPathAfterRemoteRelayCandidate() {
        pathRefresh?.cancel()
        pathRefresh = Task { [weak self, peer] in
            // WebRTC can replace a selected peer-reflexive candidate without emitting a path change.
            // Drain any in-flight report before waiting out WebRTC's 50 ms report cache.
            guard !Task.isCancelled else { return }
            _ = await peer.readStatistics()
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
            guard let revision = self?.pathRevision else { return }
            let pair = await peer.readStatistics().selectedCandidatePair
            guard let self, !closed, !Task.isCancelled, pathRevision == revision,
                  pair?.remoteType == .relay else { return }
            await peer.onPathChange?(.relay)
        }
    }

    package func close() {
        guard !closed else { return }
        closed = true
        negotiation?.cancel()
        negotiation = nil
        remoteCandidates.continuation.finish()
        pathRefresh?.cancel()
        pathRefresh = nil
        peer.onPathChange = nil
        candidateSender?.cancel()
        candidateSender = nil
        peer.close()
    }
}
