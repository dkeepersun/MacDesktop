import Foundation
@preconcurrency import WebRTC

@MainActor package struct SharedDisplaySender {
    private let sender: RTCRtpSender

    package init(sender: RTCRtpSender, configuration: SharedDisplayVideoConfiguration) throws {
        self.sender = sender
        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first else { throw WebRTCError.trackCreationFailed }
        encoding.maxFramerate = NSNumber(value: configuration.framesPerSecond)
        encoding.maxBitrateBps = NSNumber(value: configuration.maximumBitrateBitsPerSecond)
        encoding.networkPriority = .high
        encoding.bitratePriority = 4
        encoding.scaleResolutionDownBy = 1
        switch configuration.degradationPreference {
        case .maintainFramerate:
            parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainFramerate.rawValue)
        }
        sender.parameters = parameters
    }

    package func updateBitrateFloor(for pair: PeerStatistics.CandidatePair?) {
        let floor: NSNumber? = pair?.qualifiesForLANBitrateFloor == true ? 4_000_000 : nil
        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first, encoding.minBitrateBps != floor else { return }
        encoding.minBitrateBps = floor
        sender.parameters = parameters
    }
}
