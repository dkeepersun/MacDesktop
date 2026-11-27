import RemoteCore

public struct CaptureFrameCounts: Sendable {
    public var delivered: UInt64
    public var idle: UInt64

    public init(delivered: UInt64 = 0, idle: UInt64 = 0) {
        self.delivered = delivered
        self.idle = idle
    }
}

struct HostVideoSampling {
    private struct CaptureReading {
        let time: ContinuousClock.Instant
        let counts: CaptureFrameCounts

        func seconds(until end: ContinuousClock.Instant) -> Double {
            let elapsed = (end - time).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }
    }

    private let start: CaptureReading
    private var previous: CaptureReading
    private var lastVideo: (report: PeerStatistics.OutboundVideo, measuredAt: ContinuousClock.Instant)?
    private var lastNetworkInterface: VideoNetworkInterface?
    var largestKeyFrameBytes: Int? { lastVideo?.report.largestKeyFrameBytes }

    init(at time: ContinuousClock.Instant, counts: CaptureFrameCounts) {
        let reading = CaptureReading(time: time, counts: counts)
        start = reading
        previous = reading
    }

    mutating func sample(
        _ report: PeerStatistics, encoderAcceleration: VideoEncoderAcceleration,
        counts: CaptureFrameCounts, at time: ContinuousClock.Instant
    ) -> HostVideoDiagnostics {
        let reading = CaptureReading(time: time, counts: counts)
        let outbound = report.outboundVideo
        let prior = lastVideo?.report
        let network = report.selectedCandidatePair?.localNetworkInterface
        func rate(_ metric: KeyPath<PeerStatistics.OutboundVideo, Double?>) -> Double? {
            guard let outbound, let total = outbound[keyPath: metric] else { return nil }
            guard let prior else {
                // A new peer starts with zero RTP counters.
                return Self.perSecond(total, over: start.seconds(until: time))
            }
            guard outbound.id == prior.id, let baseline = prior[keyPath: metric] else { return nil }
            return Self.perSecond(total - baseline, over: outbound.timestampSeconds - prior.timestampSeconds)
        }
        let sample = Self.snapshot(
            reading, since: previous, video: outbound,
            sendFramesPerSecond: outbound?.framesPerSecond ?? rate(\.framesSent),
            bitrate: rate(\.bytesSent).map { $0 * 8 },
            network: network, encoderAcceleration: encoderAcceleration
        )
        previous = reading
        if let outbound { lastVideo = (outbound, time) }
        if let network { lastNetworkInterface = network }
        return sample
    }

    func summary(
        finalReport: PeerStatistics?, encoderAcceleration: VideoEncoderAcceleration,
        counts: CaptureFrameCounts, at time: ContinuousClock.Instant
    ) -> HostVideoDiagnostics {
        let reading = CaptureReading(time: time, counts: counts)
        let video = finalReport?.outboundVideo ?? lastVideo?.report
        let measuredAt = finalReport?.outboundVideo != nil ? time : lastVideo?.measuredAt ?? time
        let seconds = start.seconds(until: measuredAt)
        return Self.snapshot(
            reading, since: start, video: video,
            sendFramesPerSecond: Self.perSecond(video?.framesSent, over: seconds),
            bitrate: Self.perSecond(video?.bytesSent, over: seconds).map { $0 * 8 },
            network: finalReport?.selectedCandidatePair?.localNetworkInterface ?? lastNetworkInterface,
            encoderAcceleration: encoderAcceleration
        )
    }

    private static func snapshot(
        _ reading: CaptureReading, since baseline: CaptureReading, video: PeerStatistics.OutboundVideo?,
        sendFramesPerSecond: Double?, bitrate: Double?, network: VideoNetworkInterface?,
        encoderAcceleration: VideoEncoderAcceleration
    ) -> HostVideoDiagnostics {
        let counts = reading.counts
        let delivered = counts.delivered - min(counts.delivered, baseline.counts.delivered)
        return HostVideoDiagnostics(
            captureFramesPerSecond: perSecond(Double(delivered), over: baseline.seconds(until: reading.time)),
            idleFrames: counts.idle - min(counts.idle, baseline.counts.idle),
            outbound: video, sendFramesPerSecond: sendFramesPerSecond, bitrateBitsPerSecond: bitrate,
            networkInterface: network, encoderAcceleration: encoderAcceleration
        )
    }

    private static func perSecond(_ total: Double?, over seconds: Double) -> Double? {
        guard let total, total >= 0, seconds > 0 else { return nil }
        return total / seconds
    }
}
