public enum ICECandidateType: String, Sendable {
    case host
    case serverReflexive = "srflx"
    case peerReflexive = "prflx"
    case relay

    init?(sdp: String) {
        let fields = sdp.split(separator: " ")
        guard fields.count > 7, fields[6] == "typ" else { return nil }
        self.init(rawValue: String(fields[7]))
    }
}

public enum ICEConnectionPath: Sendable {
    case direct
    case relay

    init?(local: ICECandidateType?, remote: ICECandidateType?) {
        if local == .relay || remote == .relay {
            self = .relay
        } else if local != nil && remote != nil {
            self = .direct
        } else {
            return nil
        }
    }
}

public struct PeerStatistics: Sendable {
    public struct InboundVideo: Sendable {
        public let id: String
        public let timestampSeconds: Double
        public let framesPerSecond: Double?
        public let framesDecoded: Double?
        public let bytesReceived: Double?
        public let packetsReceived: Double?
        public let packetsLost: Double?

        public init(
            id: String, timestampSeconds: Double, framesPerSecond: Double?, framesDecoded: Double?,
            bytesReceived: Double?, packetsReceived: Double?, packetsLost: Double?
        ) {
            self.id = id
            self.timestampSeconds = timestampSeconds
            self.framesPerSecond = framesPerSecond
            self.framesDecoded = framesDecoded
            self.bytesReceived = bytesReceived
            self.packetsReceived = packetsReceived
            self.packetsLost = packetsLost
        }
    }

    public struct CandidatePair: Sendable {
        public let localType: ICECandidateType?
        public let remoteType: ICECandidateType?
        public let roundTripTimeSeconds: Double?
        public var path: ICEConnectionPath? { ICEConnectionPath(local: localType, remote: remoteType) }

        public init(localType: ICECandidateType?, remoteType: ICECandidateType?, roundTripTimeSeconds: Double?) {
            self.localType = localType
            self.remoteType = remoteType
            self.roundTripTimeSeconds = roundTripTimeSeconds
        }
    }

    public let inboundVideo: InboundVideo?
    public let selectedCandidatePair: CandidatePair?

    public init(inboundVideo: InboundVideo? = nil, selectedCandidatePair: CandidatePair? = nil) {
        self.inboundVideo = inboundVideo
        self.selectedCandidatePair = selectedCandidatePair
    }
}
