import Foundation
import Synchronization
@preconcurrency import WebRTC

final class FlexFECRecoveryLog: Sendable {
    private struct Stream: Hashable {
        let media: UInt32
        let fec: UInt32
    }

    private let samples = Mutex<[Stream: Int]>([:])
    @MainActor private let logger: RTCCallbackLogger

    @MainActor init() {
        logger = RTCCallbackLogger()
        // M158 logs at most one actual recovery every ten seconds at Info.
        logger.severity = .info
        logger.start { @Sendable [weak self] message in self?.record(message) }
    }

    @MainActor func stop() { logger.stop() }

    func count(media: UInt32, fec: UInt32) -> Int {
        samples.withLock { $0[Stream(media: media, fec: fec), default: 0] }
    }

    private func record(_ message: String) {
        guard let prefix = message.range(of: "Recovered media packet with SSRC: "),
              let media = UInt32(message[prefix.upperBound...].prefix { $0.isASCII && $0.isNumber }),
              let delimiter = message.range(of: " from FlexFEC stream with SSRC: ", range: prefix.upperBound..<message.endIndex),
              let fec = UInt32(message[delimiter.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
        else { return }
        samples.withLock { $0[Stream(media: media, fec: fec), default: 0] += 1 }
    }
}
