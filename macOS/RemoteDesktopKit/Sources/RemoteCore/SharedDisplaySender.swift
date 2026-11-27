import Foundation
@preconcurrency import WebRTC

@MainActor package struct SharedDisplaySender {
    private enum Resolution: Double {
        case full = 1
        case twoThirds = 1.5
        case half = 2
    }

    private let sender: RTCRtpSender
    private var resolution = Resolution.full
    private var recovery: (
        pairID: String, selectionChangeCount: UInt32, startedAt: ContinuousClock.Instant, sampledAt: ContinuousClock.Instant
    )?

    package init(sender: RTCRtpSender, configuration: SharedDisplayVideoConfiguration) throws {
        self.sender = sender
        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first else { throw WebRTCError.trackCreationFailed }
        encoding.maxFramerate = NSNumber(value: configuration.framesPerSecond)
        encoding.maxBitrateBps = NSNumber(value: configuration.maximumBitrateBitsPerSecond)
        encoding.networkPriority = .high
        encoding.bitratePriority = 4
        encoding.scaleResolutionDownBy = NSNumber(value: resolution.rawValue)
        switch configuration.degradationPreference {
        case .maintainFramerate:
            // Keep native CPU and QP adaptation from changing resolution outside the bandwidth recovery window.
            parameters.degradationPreference = NSNumber(
                value: RTCDegradationPreference.maintainFramerateAndResolution.rawValue
            )
        }
        sender.parameters = parameters
    }

    package mutating func update(pair: PeerStatistics.CandidatePair?, now: ContinuousClock.Instant) {
        let usesLANVideoPolicy = pair?.qualifiesForLANBitrateFloor == true
        if usesLANVideoPolicy {
            resolution = .full
            recovery = nil
        } else {
            adaptResolution(to: pair, now: now)
        }

        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first else { return }
        let floor: NSNumber? = usesLANVideoPolicy ? 4_000_000 : nil
        guard encoding.minBitrateBps != floor || encoding.scaleResolutionDownBy?.doubleValue != resolution.rawValue
        else { return }
        encoding.minBitrateBps = floor
        encoding.scaleResolutionDownBy = NSNumber(value: resolution.rawValue)
        sender.parameters = parameters
    }

    private mutating func adaptResolution(to pair: PeerStatistics.CandidatePair?, now: ContinuousClock.Instant) {
        guard let pair, let bitrate = pair.availableOutgoingBitrate else {
            recovery = nil
            return
        }
        if bitrate < 4_500_000 {
            resolution = .half
            recovery = nil
            return
        }
        if bitrate < 8_000_000 && resolution == .full {
            resolution = .twoThirds
            recovery = nil
            return
        }
        let recoveryThreshold: Double
        let higherResolution: Resolution
        switch resolution {
        case .full: return
        case .twoThirds: (recoveryThreshold, higherResolution) = (10_000_000, .full)
        case .half: (recoveryThreshold, higherResolution) = (6_000_000, .twoThirds)
        }
        guard let pairID = pair.id, let selectionChangeCount = pair.selectionChangeCount,
              bitrate >= recoveryThreshold else {
            recovery = nil
            return
        }
        guard let recovery, recovery.pairID == pairID, recovery.selectionChangeCount == selectionChangeCount,
              now - recovery.sampledAt <= .seconds(2) else {
            recovery = (pairID, selectionChangeCount, now, now)
            return
        }
        if now - recovery.startedAt >= .seconds(5) {
            resolution = higherResolution
            self.recovery = nil
            return
        }
        self.recovery?.sampledAt = now
    }
}
