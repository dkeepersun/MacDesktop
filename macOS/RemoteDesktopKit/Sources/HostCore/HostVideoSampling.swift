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
    private let startTime: ContinuousClock.Instant
    private let startCounts: CaptureFrameCounts
    private var previousTime: ContinuousClock.Instant
    private var previousCounts: CaptureFrameCounts
    private var lastReport = PeerStatistics()
    private var lastBitrate: Double?

    init(at time: ContinuousClock.Instant, counts: CaptureFrameCounts) {
        startTime = time
        startCounts = counts
        previousTime = time
        previousCounts = counts
    }

    mutating func sample(
        _ report: PeerStatistics, counts: CaptureFrameCounts, at time: ContinuousClock.Instant
    ) -> HostVideoDiagnostics {
        lastBitrate = Self.bitrate(report.outboundVideo, since: lastReport.outboundVideo)
        lastReport = report
        let diagnostics = snapshot(counts, time: time, since: previousTime, baseline: previousCounts)
        previousTime = time
        previousCounts = counts
        return diagnostics
    }

    func summary(counts: CaptureFrameCounts, at time: ContinuousClock.Instant) -> HostVideoDiagnostics {
        snapshot(counts, time: time, since: startTime, baseline: startCounts)
    }

    private func snapshot(
        _ counts: CaptureFrameCounts, time: ContinuousClock.Instant,
        since baselineTime: ContinuousClock.Instant, baseline: CaptureFrameCounts
    ) -> HostVideoDiagnostics {
        let elapsed = (time - baselineTime).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let delivered = counts.delivered - min(counts.delivered, baseline.delivered)
        return HostVideoDiagnostics(
            captureFramesPerSecond: seconds > 0 ? Double(delivered) / seconds : nil,
            idleFrames: counts.idle - min(counts.idle, baseline.idle),
            outbound: lastReport.outboundVideo, bitrateBitsPerSecond: lastBitrate,
            networkInterface: lastReport.selectedCandidatePair?.localNetworkInterface
        )
    }

    private static func bitrate(
        _ current: PeerStatistics.OutboundVideo?, since previous: PeerStatistics.OutboundVideo?
    ) -> Double? {
        guard let current, let previous, current.id == previous.id,
              current.timestampSeconds > previous.timestampSeconds,
              let currentBytes = current.bytesSent, let previousBytes = previous.bytesSent,
              currentBytes >= previousBytes else { return nil }
        return (currentBytes - previousBytes) * 8 / (current.timestampSeconds - previous.timestampSeconds)
    }
}
