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
    public struct DecodedVideoQuality: Sendable {
        public let qp: Int
        public let averageQP: Double
        public let clarityDuration: Duration?
        public let isClarityDurationEstimated: Bool
        package let measuredFrom: ContinuousClock.Instant?

        public init(qp: Int, averageQP: Double, clarityDuration: Duration?, isClarityDurationEstimated: Bool = false) {
            self.init(qp: qp, averageQP: averageQP, clarityDuration: clarityDuration,
                      isClarityDurationEstimated: isClarityDurationEstimated, measuredFrom: nil)
        }

        package init(qp: Int, averageQP: Double, clarityDuration: Duration?, isClarityDurationEstimated: Bool,
                     measuredFrom: ContinuousClock.Instant?) {
            self.qp = qp
            self.averageQP = averageQP
            self.clarityDuration = clarityDuration
            self.isClarityDurationEstimated = isClarityDurationEstimated
            self.measuredFrom = measuredFrom
        }
    }

    public struct OutboundVideo: Sendable {
        public let id: String
        public let timestampSeconds: Double
        public let framesPerSecond: Double?
        public let framesSent: Double?
        public let framesEncoded: Double?
        public let totalEncodeTime: Double?
        public let bytesSent: Double?
        public let targetBitrate: Double?
        public let qualityLimitationReason: String?
        public let qualityLimitationDurations: [String: Double]?
        public let encoderImplementation: String?
        public let powerEfficientEncoder: Bool?
        public let largestKeyFrameBytes: Int?

        public init(
            id: String, timestampSeconds: Double, framesPerSecond: Double? = nil,
            framesSent: Double? = nil,
            framesEncoded: Double? = nil, totalEncodeTime: Double? = nil, bytesSent: Double? = nil,
            targetBitrate: Double? = nil, qualityLimitationReason: String? = nil,
            qualityLimitationDurations: [String: Double]? = nil, encoderImplementation: String? = nil,
            powerEfficientEncoder: Bool? = nil, largestKeyFrameBytes: Int? = nil
        ) {
            self.id = id
            self.timestampSeconds = timestampSeconds
            self.framesPerSecond = framesPerSecond
            self.framesSent = framesSent
            self.framesEncoded = framesEncoded
            self.totalEncodeTime = totalEncodeTime
            self.bytesSent = bytesSent
            self.targetBitrate = targetBitrate
            self.qualityLimitationReason = qualityLimitationReason
            self.qualityLimitationDurations = qualityLimitationDurations
            self.encoderImplementation = encoderImplementation
            self.powerEfficientEncoder = powerEfficientEncoder
            self.largestKeyFrameBytes = largestKeyFrameBytes
        }
    }

    public struct VideoRecovery: Sendable {
        public let nackCount: Double?
        public let pliCount: Double?
        public let firCount: Double?
        public let retransmittedPackets: Double?
        public let fecPacketsReceived: Double?
        public let fecPacketsDiscarded: Double?
        public let observedFECRecoveries: Int?

        public init(
            nackCount: Double? = nil, pliCount: Double? = nil, firCount: Double? = nil,
            retransmittedPackets: Double? = nil, fecPacketsReceived: Double? = nil, fecPacketsDiscarded: Double? = nil,
            observedFECRecoveries: Int? = nil
        ) {
            self.nackCount = nackCount
            self.pliCount = pliCount
            self.firCount = firCount
            self.retransmittedPackets = retransmittedPackets
            self.fecPacketsReceived = fecPacketsReceived
            self.fecPacketsDiscarded = fecPacketsDiscarded
            self.observedFECRecoveries = observedFECRecoveries
        }
    }

    public struct InboundVideo: Sendable {
        public let id: String
        public let timestampSeconds: Double
        public let framesPerSecond: Double?
        public let framesDecoded: Double?
        public let bytesReceived: Double?
        public let packetsReceived: Double?
        public let packetsLost: Double?
        public let jitterBufferDelay: Double?
        public let jitterBufferEmittedCount: Double?
        public let totalDecodeTime: Double?
        public let totalProcessingDelay: Double?
        public let framesDropped: Double?
        public let freezeCount: Double?
        public let totalFreezesDuration: Double?
        public let decoderImplementation: String?
        public let jitterBufferTargetDelay: Double?
        public let frameWidth: Double?
        public let frameHeight: Double?
        public let recovery: VideoRecovery

        public init(
            id: String, timestampSeconds: Double, framesPerSecond: Double?, framesDecoded: Double?,
            bytesReceived: Double?, packetsReceived: Double?, packetsLost: Double?,
            jitterBufferDelay: Double? = nil, jitterBufferEmittedCount: Double? = nil, totalDecodeTime: Double? = nil,
            totalProcessingDelay: Double? = nil, framesDropped: Double? = nil, freezeCount: Double? = nil,
            totalFreezesDuration: Double? = nil, decoderImplementation: String? = nil,
            jitterBufferTargetDelay: Double? = nil, frameWidth: Double? = nil, frameHeight: Double? = nil,
            recovery: VideoRecovery = .init()
        ) {
            self.id = id
            self.timestampSeconds = timestampSeconds
            self.framesPerSecond = framesPerSecond
            self.framesDecoded = framesDecoded
            self.bytesReceived = bytesReceived
            self.packetsReceived = packetsReceived
            self.packetsLost = packetsLost
            self.jitterBufferDelay = jitterBufferDelay
            self.jitterBufferEmittedCount = jitterBufferEmittedCount
            self.totalDecodeTime = totalDecodeTime
            self.totalProcessingDelay = totalProcessingDelay
            self.framesDropped = framesDropped
            self.freezeCount = freezeCount
            self.totalFreezesDuration = totalFreezesDuration
            self.decoderImplementation = decoderImplementation
            self.jitterBufferTargetDelay = jitterBufferTargetDelay
            self.frameWidth = frameWidth
            self.frameHeight = frameHeight
            self.recovery = recovery
        }
    }

    public struct CandidatePair: Sendable {
        public let localType: ICECandidateType?
        public let remoteType: ICECandidateType?
        public let roundTripTimeSeconds: Double?
        public let localNetworkInterface: VideoNetworkInterface?
        // Everything sent on the pair, including RTCP, data channels and bandwidth probes.
        public let bytesSent: Double?
        package let qualifiesForLANBitrateFloor: Bool
        public var path: ICEConnectionPath? { ICEConnectionPath(local: localType, remote: remoteType) }

        public init(
            localType: ICECandidateType?, remoteType: ICECandidateType?, roundTripTimeSeconds: Double?,
            localNetworkInterface: VideoNetworkInterface? = nil
        ) {
            self.init(localType: localType, remoteType: remoteType, roundTripTimeSeconds: roundTripTimeSeconds,
                      localNetworkInterface: localNetworkInterface, qualifiesForLANBitrateFloor: false)
        }

        package init(
            localType: ICECandidateType?, remoteType: ICECandidateType?, roundTripTimeSeconds: Double?,
            localNetworkInterface: VideoNetworkInterface?, qualifiesForLANBitrateFloor: Bool, bytesSent: Double? = nil
        ) {
            self.localType = localType
            self.remoteType = remoteType
            self.roundTripTimeSeconds = roundTripTimeSeconds
            self.localNetworkInterface = localNetworkInterface
            self.bytesSent = bytesSent
            self.qualifiesForLANBitrateFloor = qualifiesForLANBitrateFloor
        }
    }

    public let inboundVideo: InboundVideo?
    public let outboundVideo: OutboundVideo?
    public let selectedCandidatePair: CandidatePair?
    public let decodedVideoQuality: DecodedVideoQuality?

    public init(
        inboundVideo: InboundVideo? = nil, outboundVideo: OutboundVideo? = nil,
        selectedCandidatePair: CandidatePair? = nil, decodedVideoQuality: DecodedVideoQuality? = nil
    ) {
        self.inboundVideo = inboundVideo
        self.outboundVideo = outboundVideo
        self.selectedCandidatePair = selectedCandidatePair
        self.decodedVideoQuality = decodedVideoQuality
    }
}
