import RemoteCore

public struct ControllerSessionStatistics: Sendable {
    public enum Path: Sendable { case direct, relay }

    public let framesPerSecond: Double?
    public let bitrateBitsPerSecond: Double?
    public let packetLoss: Double?
    public let roundTripTimeMilliseconds: Double?
    public let path: Path?

    init(report: PeerStatistics, previousVideo: PeerStatistics.InboundVideo?) {
        let pair = report.selectedCandidatePair
        roundTripTimeMilliseconds = pair?.roundTripTimeSeconds.map { $0 * 1_000 }
        path = Self.path(for: pair)

        guard let video = report.inboundVideo, let previousVideo, video.id == previousVideo.id,
              video.timestampSeconds > previousVideo.timestampSeconds else {
            framesPerSecond = report.inboundVideo?.framesPerSecond
            bitrateBitsPerSecond = nil
            packetLoss = nil
            return
        }

        let elapsed = video.timestampSeconds - previousVideo.timestampSeconds
        func change(_ metric: KeyPath<PeerStatistics.InboundVideo, Double?>) -> Double? {
            guard let first = previousVideo[keyPath: metric], let last = video[keyPath: metric] else { return nil }
            return last - first
        }

        framesPerSecond = video.framesPerSecond ?? change(\.framesDecoded).flatMap { $0 >= 0 ? $0 / elapsed : nil }
        bitrateBitsPerSecond = change(\.bytesReceived).flatMap { $0 >= 0 ? $0 * 8 / elapsed : nil }
        if let received = change(\.packetsReceived), received >= 0, let lost = change(\.packetsLost) {
            // Late or duplicate packets can reduce WebRTC's cumulative loss estimate.
            let lost = max(0, lost)
            let total = received + lost
            packetLoss = total > 0 ? lost / total : nil
        } else {
            packetLoss = nil
        }
    }

    private static func path(for pair: PeerStatistics.CandidatePair?) -> Path? {
        if pair?.localType == .relay || pair?.remoteType == .relay { return .relay }
        guard pair?.localType != nil, pair?.remoteType != nil else { return nil }
        return .direct
    }
}
