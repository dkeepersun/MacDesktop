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
        parameters.degradationPreference = configuration.degradationPreference.rtcValue
        sender.parameters = parameters
    }

    /// Updates the running sender in place; neither change needs a new offer.
    package func apply(_ request: SessionVideoRequest) {
        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first else { return }
        encoding.isActive = !request.paused
        parameters.degradationPreference = SharedDisplayVideoConfiguration.DegradationPreference(request.priority).rtcValue
        sender.parameters = parameters
    }

    package func updateBitrateFloor(for pair: PeerStatistics.CandidatePair?) {
        let floor: NSNumber? = pair?.qualifiesForLANBitrateFloor == true ? 4_000_000 : nil
        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first, encoding.minBitrateBps != floor else { return }
        encoding.minBitrateBps = floor
        sender.parameters = parameters
    }

    func sdpWithStartBitrate(_ sdp: String) -> String {
        var lines = sdp.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let video = lines.firstIndex(where: { $0.hasPrefix("m=video ") }) else { return sdp }
        let end = lines[(video + 1)...].firstIndex { $0.hasPrefix("m=") } ?? lines.endIndex
        let attributes = (video + 1)..<end
        let mappingPrefix = "a=rtpmap:"
        let payloads = Set(lines[attributes].compactMap { line -> Substring? in
            guard line.hasPrefix(mappingPrefix) else { return nil }
            let mapping = line.dropFirst(mappingPrefix.count).split(separator: " ", maxSplits: 1)
            guard mapping.count == 2, mapping[1].lowercased() == "h264/90000" else { return nil }
            return mapping[0]
        })
        guard !payloads.isEmpty else { return sdp }

        let formatPrefix = "a=fmtp:"
        let bitrateKey = "x-google-start-bitrate"
        for index in attributes where lines[index].hasPrefix(formatPrefix) {
            let format = lines[index].dropFirst(formatPrefix.count).split(separator: " ", maxSplits: 1)
            guard format.count == 2, payloads.contains(format[0]) else { continue }
            var parameters = format[1].split(separator: ";").filter {
                $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) != bitrateKey
            }
            parameters.append("\(bitrateKey)=4000")
            lines[index] = "\(formatPrefix)\(format[0]) \(parameters.joined(separator: ";"))"[...]
        }
        return lines.joined(separator: "\r\n")
    }
}

private extension SharedDisplayVideoConfiguration.DegradationPreference {
    var rtcValue: NSNumber {
        switch self {
        case .maintainResolution: NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
        case .maintainFramerate: NSNumber(value: RTCDegradationPreference.maintainFramerate.rawValue)
        }
    }
}
