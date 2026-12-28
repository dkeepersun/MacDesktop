import CoreVideo
import Foundation

package enum SessionDataChannelLabel: String, Sendable {
    case input, pointer, transfer, videoRefinement
}

public enum InputChannelEvent: Sendable {
    case opened
    case message(InputMessage)
    case hostVideoDiagnostics(HostVideoDiagnostics)
    case sessionVideo(SessionVideoRequest)
    case hostCaptureStatus(HostCaptureStatus)
    case hostGoServiceWarning(Bool)
    /// The other end ended the session on purpose and is closing its peer. A host gives its reason: `peerEnded`,
    /// `hostDisconnected`, `hostUpdating` or `hostGoServiceTimeout`. A controller gives no reason.
    case sessionEnded(DisconnectReason?)
    case closed
}

/// Sent on the input channel just before a peer closes for a session ended on purpose: by the controller
/// when the user ends it (DKS-470), by the host when someone disconnects it on the Mac mini, signs out or
/// quits the host (DKS-483), or the host installs an update (DKS-595).
///
/// The peer belongs to one session, so the notice needs no session ID. It reaches the other end while the
/// Go service is unreachable.
package struct SessionEndNotice: Codable, Sendable {
    private enum Kind: String, Codable { case sessionEnd }
    package static let maxFrameBytes = 64
    private var type = Kind.sessionEnd
    /// Only the host sends one.
    package let reason: DisconnectReason?

    package init(reason: DisconnectReason? = nil) {
        self.reason = reason
    }
}

package struct HostGoServiceWarning: Codable, Sendable {
    private enum Kind: String, Codable { case hostGoServiceWarning }
    package static let maxFrameBytes = 64
    private var type = Kind.hostGoServiceWarning
    package let active: Bool

    package init(active: Bool) {
        self.active = active
    }
}

package enum InputChannelMessage {
    case input(InputMessage)
    case cursor(CursorShape)
    case hostVideoDiagnostics(HostVideoDiagnostics)
    case sessionVideo(SessionVideoRequest)
    case hostCaptureStatus(HostCaptureStatus)
    case sessionEnd(SessionEndNotice)
    case hostGoServiceWarning(HostGoServiceWarning)
}

package struct InputChannelReceiver {
    private var cursorReceiver = CursorShapeReceiver()

    package init() {}

    package mutating func receive(_ data: Data) -> InputChannelMessage? {
        let decoder = JSONDecoder()
        if let message = try? decoder.decode(InputMessage.self, from: data) {
            return .input(message)
        }
        if data.count <= HostVideoDiagnostics.maxFrameBytes,
           let sample = try? decoder.decode(HostVideoDiagnostics.self, from: data), sample.isValid {
            return .hostVideoDiagnostics(sample)
        }
        if data.count <= SessionVideoRequest.maxFrameBytes,
           let request = try? decoder.decode(SessionVideoRequest.self, from: data) {
            return .sessionVideo(request)
        }
        if data.count <= HostCaptureStatus.maxFrameBytes,
           let status = try? decoder.decode(HostCaptureStatus.self, from: data) {
            return .hostCaptureStatus(status)
        }
        if data.count <= SessionEndNotice.maxFrameBytes, let notice = try? decoder.decode(SessionEndNotice.self, from: data) {
            return .sessionEnd(notice)
        }
        if data.count <= HostGoServiceWarning.maxFrameBytes,
           let warning = try? decoder.decode(HostGoServiceWarning.self, from: data) {
            return .hostGoServiceWarning(warning)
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

public enum SharedDisplayClarity {
    /// The shared display is clear once the two latest frames of an image average a QP below this, the low
    /// quality-scaling threshold of WebRTC's VideoToolbox H.264 encoder. The controller reports clarity and
    /// the host stops refining at the same value.
    public static let clearAverageQP = 28.0

    /// Two consecutive frames, so a single low-QP inter frame does not hide a poor first frame.
    public static func averageQP(previous: Int?, newest: Int) -> Double {
        previous.map { Double($0 + newest) / 2 } ?? Double(newest)
    }

    public static func isClear(averageQP: Double) -> Bool { averageQP < clearAverageQP }
}

public struct SharedDisplayFrameOptions: Sendable {
    public let refinementAge: Duration
    public let forceKeyFrame: Bool
    /// Runs when the encoder produces the frame, with the QP it reported (nil when unknown).
    public let onEncoded: (@Sendable (_ qp: Int?) -> Void)?
    public let onDelivered: (@Sendable () -> Void)?

    public init(refinementAge: Duration = .zero, forceKeyFrame: Bool = false,
                onEncoded: (@Sendable (_ qp: Int?) -> Void)? = nil, onDelivered: (@Sendable () -> Void)? = nil) {
        self.refinementAge = refinementAge
        self.forceKeyFrame = forceKeyFrame
        self.onEncoded = onEncoded
        self.onDelivered = onDelivered
    }
}

public protocol SharedDisplayVideoSink: AnyObject, Sendable {
    /// Whether the controller can acknowledge a refinement after decoding it.
    var confirmsRefinementDelivery: Bool { get }
    /// Returns whether the transport accepted the frame. The optional callback runs when the encoder produces it.
    @discardableResult func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions
    ) -> Bool
}

public extension SharedDisplayVideoSink {
    var confirmsRefinementDelivery: Bool { false }

    @discardableResult func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, onEncoded: (@Sendable (_ qp: Int?) -> Void)? = nil
    ) -> Bool {
        capture(buffer, timestampNanoseconds: timestampNanoseconds, options: .init(onEncoded: onEncoded))
    }
}

@MainActor public protocol SessionPeer: AnyObject {
    var onPathChange: PeerPathHandler? { get set }
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)? { get set }
    var localCandidates: AsyncStream<ICECandidate> { get }
    var onInput: ((InputChannelEvent) -> Void)? { get set }
    var onPointer: ((InputChannelEvent) -> Void)? { get set }
    var hasInputBufferCapacity: Bool { get }
    func sendInput(_ message: InputMessage) -> Bool
    var transferChannel: (any TransferChannel)? { get }
    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws
    func makeAnswer() async throws -> String
    func addRemoteCandidate(_ candidate: ICECandidate) async throws
    func readStatistics() async -> PeerStatistics
    func close()
}

@MainActor public protocol HostSessionPeer: SessionPeer {
    var encoderAcceleration: VideoEncoderAcceleration { get }
    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink
    func createDataChannel(label: String) throws
    func makeOffer() async throws -> String
    func sendCursor(_ shape: CursorShape) async -> Bool
    func sendVideoDiagnostics(_ sample: HostVideoDiagnostics) -> Bool
    func sendCaptureStatus(_ status: HostCaptureStatus) -> Bool
    func sendGoServiceWarning(_ visible: Bool) -> Bool
    /// Applies the controller's picture settings to the shared display sender without renegotiating.
    func applySessionVideo(_ request: SessionVideoRequest)
    func closeWithFinalStatistics() -> Task<PeerStatistics?, Never>
    /// Tells the controller over the input channel why the host ends the session (DKS-483).
    func sendSessionEnd(reason: DisconnectReason) -> Bool
}

public extension HostSessionPeer {
    var encoderAcceleration: VideoEncoderAcceleration { .unknown }
    func applySessionVideo(_ request: SessionVideoRequest) {}
    func sendGoServiceWarning(_ visible: Bool) -> Bool { false }
    func sendSessionEnd(reason: DisconnectReason) -> Bool { false }
}

public enum ICEConnectivityChange: Equatable, Sendable { case disconnected, restored }

@MainActor public protocol ControllerSessionPeer: SessionPeer {
    var onCursor: ((CursorShape) -> Void)? { get set }
    var isPointerChannelOpen: Bool { get }
    func sendPointer(_ message: InputMessage) -> Bool
    func sendSessionVideo(_ request: SessionVideoRequest) -> Bool
    func sendSessionEnd() -> Bool
}

public extension ControllerSessionPeer {
    func sendSessionVideo(_ request: SessionVideoRequest) -> Bool { false }
    func sendSessionEnd() -> Bool { false }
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
    package private(set) var clipboardTransfer: ClipboardTransfer?

    package init(id: String, peer: any SessionPeer) {
        self.id = id
        self.peer = peer
    }

    package func installClipboardTransfer(
        clipboard: (any Clipboard)?, role: ClipboardTransfer.Role, enabled: Bool = true,
        sleep: @escaping TransferSleep, files: FileTransferConfiguration? = nil,
        onEvent: ((ClipboardTransferEvent) -> Void)? = nil
    ) {
        files?.scheduleStagingCleanup()
        guard let clipboard, let channel = peer.transferChannel else { return }
        clipboardTransfer = ClipboardTransfer(clipboard: clipboard, channel: channel, role: role,
                                              enabled: enabled, sleep: sleep, files: files, onEvent: onEvent)
    }

    package func observePath(_ handler: @escaping PeerPathHandler) {
        peer.onPathChange = { [weak self] path in
            guard let self, !closed else { return }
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

    package func closeClipboardTransfer() {
        clipboardTransfer?.close()
        clipboardTransfer = nil
    }

    @discardableResult
    package func close(
        readFinalHostStatistics: Bool = false, allowTimeForSessionEnd: Bool = false
    ) -> Task<PeerStatistics?, Never>? {
        guard !closed else { return nil }
        closed = true
        negotiation?.cancel()
        negotiation = nil
        remoteCandidates.continuation.finish()
        peer.onPathChange = nil
        peer.onICEConnectivityChange = nil
        candidateSender?.cancel()
        candidateSender = nil
        closeClipboardTransfer()
        if allowTimeForSessionEnd {
            // Only the transport stays open while SCTP has time to retransmit the end notice.
            let delivery = AsyncStream.makeStream(of: Void.self)
            peer.onInput = { event in
                if case .closed = event { delivery.continuation.finish() }
            }
            return Task {
                let deadline = Task {
                    try? await Task.sleep(for: .seconds(4))
                    delivery.continuation.finish()
                }
                var waiting = delivery.stream.makeAsyncIterator()
                _ = await waiting.next()
                deadline.cancel()
                peer.onInput = nil
                return await closePeer(readFinalHostStatistics: readFinalHostStatistics)?.value
            }
        }
        return closePeer(readFinalHostStatistics: readFinalHostStatistics)
    }

    private func closePeer(readFinalHostStatistics: Bool) -> Task<PeerStatistics?, Never>? {
        if readFinalHostStatistics, let host = peer as? any HostSessionPeer {
            return host.closeWithFinalStatistics()
        }
        peer.close()
        return nil
    }
}
