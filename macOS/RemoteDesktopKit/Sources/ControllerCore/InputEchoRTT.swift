import CryptoKit
import Foundation
import RemoteCore

public struct InputEchoRTT {
    public static let windowSeconds = 5

    public let average: Duration
    public let maximum: Duration
}

struct InputEchoTracker {
    private struct Send {
        let id: UInt64
        let offset: UInt64
    }

    private struct Sample {
        let receivedAt: ContinuousClock.Instant
        let rtt: Duration
    }

    private static let window = Duration.seconds(InputEchoRTT.windowSeconds)
    private var origin: ContinuousClock.Instant?
    private var timingKey: SymmetricKey?
    private var sending: (id: UInt64, timing: InputMessage.EchoTiming, echoedAt: ContinuousClock.Instant?)?
    private var lastSent: Send?
    private var lastEchoed = Send(id: 0, offset: 0)
    private var samples: ArraySlice<Sample> = []

    mutating func beginSend(_ id: UInt64, at now: ContinuousClock.Instant) -> InputMessage.EchoTiming {
        if origin == nil {
            origin = now
            lastEchoed = Send(id: id - 1, offset: 0)
        }
        let elapsed = (origin ?? now).duration(to: now).components
        let offset = UInt64(elapsed.seconds) * 1_000_000_000 + UInt64(elapsed.attoseconds / 1_000_000_000)
        let key = timingKey ?? SymmetricKey(size: .bits256)
        timingKey = key
        let code = HMAC<SHA256>.authenticationCode(for: Self.timingPayload(id, offset), using: key)
        let timing = InputMessage.EchoTiming(sentAtNanoseconds: offset, authenticationCode: Data(code))
        sending = (id, timing, nil)
        return timing
    }

    mutating func finishSend(accepted: Bool) {
        guard let sending else { return }
        self.sending = nil
        guard accepted else { return }
        lastSent = Send(id: sending.id, offset: sending.timing.sentAtNanoseconds)
        if let echoedAt = sending.echoedAt {
            receive(sending.id, timing: sending.timing, at: echoedAt)
        }
    }

    mutating func receive(_ id: UInt64, timing: InputMessage.EchoTiming, at now: ContinuousClock.Instant) {
        let offset = timing.sentAtNanoseconds
        // IDs of successful sends are consecutive, and the ordered channel retires earlier IDs.
        guard id > lastEchoed.id, offset >= lastEchoed.offset else { return }
        if sending?.id == id {
            // An adapter can echo synchronously. Commit the sample only if the send succeeds.
            if sending?.timing == timing, sending?.echoedAt == nil { sending?.echoedAt = now }
            return
        }
        guard let origin, let timingKey, let lastSent, id <= lastSent.id, offset <= lastSent.offset,
              id != lastSent.id || offset == lastSent.offset,
              HMAC<SHA256>.isValidAuthenticationCode(
                timing.authenticationCode, authenticating: Self.timingPayload(id, offset), using: timingKey
              ) else { return }
        let rtt = origin.duration(to: now) - .nanoseconds(offset)
        guard rtt >= .zero else { return }
        lastEchoed = Send(id: id, offset: offset)
        while let oldest = samples.first, oldest.receivedAt.duration(to: now) > Self.window {
            samples.removeFirst()
        }
        // Reclaim the retained prefix once it is larger than the live samples.
        if samples.startIndex > samples.count { samples = Array(samples)[...] }
        samples.append(Sample(receivedAt: now, rtt: rtt))
    }

    private static func timingPayload(_ id: UInt64, _ offset: UInt64) -> Data {
        [id.bigEndian, offset.bigEndian].withUnsafeBytes { Data($0) }
    }

    func summary(at now: ContinuousClock.Instant) -> InputEchoRTT? {
        var total = Duration.zero
        var maximum = Duration.zero
        var count = 0
        for sample in samples.reversed() {
            guard sample.receivedAt.duration(to: now) <= Self.window else { break }
            total += sample.rtt
            maximum = max(maximum, sample.rtt)
            count += 1
        }
        guard count > 0 else { return nil }
        return InputEchoRTT(average: total / count, maximum: maximum)
    }
}
