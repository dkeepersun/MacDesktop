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

    init(at time: ContinuousClock.Instant, counts: CaptureFrameCounts) {
        let reading = CaptureReading(time: time, counts: counts)
        start = reading
        previous = reading
    }

    mutating func sample(
        _ report: PeerStatistics, counts: CaptureFrameCounts, at time: ContinuousClock.Instant
    ) -> HostVideoDiagnostics {
        let reading = CaptureReading(time: time, counts: counts)
        let outbound = report.outboundVideo
        let prior = lastVideo?.report
        let network = report.selectedCandidatePair?.localNetworkInterface
        let sample = Self.snapshot(
            reading, since: previous, video: outbound,
            sendFramesPerSecond: outbound?.framesPerSecond ?? Self.rate(\.framesSent, for: outbound, since: prior),
            bitrate: Self.rate(\.bytesSent, for: outbound, since: prior).map { $0 * 8 },
            network: network
        )
        previous = reading
        if let outbound { lastVideo = (outbound, time) }
        if let network { lastNetworkInterface = network }
        return sample
    }

    func summary(
        finalReport: PeerStatistics?, counts: CaptureFrameCounts, at time: ContinuousClock.Instant
    ) -> HostVideoDiagnostics {
        let reading = CaptureReading(time: time, counts: counts)
        let video = finalReport?.outboundVideo ?? lastVideo?.report
        let measuredAt = finalReport?.outboundVideo != nil ? time : lastVideo?.measuredAt ?? time
        let seconds = start.seconds(until: measuredAt)
        return Self.snapshot(
            reading, since: start, video: video,
            sendFramesPerSecond: Self.perSecond(video?.framesSent, over: seconds),
            bitrate: Self.perSecond(video?.bytesSent, over: seconds).map { $0 * 8 },
            network: finalReport?.selectedCandidatePair?.localNetworkInterface ?? lastNetworkInterface
        )
    }

    private static func snapshot(
        _ reading: CaptureReading, since baseline: CaptureReading, video: PeerStatistics.OutboundVideo?,
        sendFramesPerSecond: Double?, bitrate: Double?, network: VideoNetworkInterface?
    ) -> HostVideoDiagnostics {
        let counts = reading.counts
        let delivered = counts.delivered - min(counts.delivered, baseline.counts.delivered)
        return HostVideoDiagnostics(
            captureFramesPerSecond: perSecond(Double(delivered), over: baseline.seconds(until: reading.time)),
            idleFrames: counts.idle - min(counts.idle, baseline.counts.idle),
            outbound: video, sendFramesPerSecond: sendFramesPerSecond, bitrateBitsPerSecond: bitrate,
            networkInterface: network
        )
    }

    private static func rate(
        _ metric: KeyPath<PeerStatistics.OutboundVideo, Double?>,
        for current: PeerStatistics.OutboundVideo?, since previous: PeerStatistics.OutboundVideo?
    ) -> Double? {
        guard let current, let previous, current.id == previous.id,
              let first = previous[keyPath: metric], let last = current[keyPath: metric] else { return nil }
        return perSecond(last - first, over: current.timestampSeconds - previous.timestampSeconds)
    }

    private static func perSecond(_ total: Double?, over seconds: Double) -> Double? {
        guard let total, total >= 0, seconds > 0 else { return nil }
        return total / seconds
    }
}
