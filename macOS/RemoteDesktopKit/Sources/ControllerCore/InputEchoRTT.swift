public struct InputEchoRTT {
    public static let windowSeconds = 5

    public let average: Duration
    public let maximum: Duration
}

struct InputEchoTracker {
    private struct Sample {
        let receivedAt: ContinuousClock.Instant
        let rtt: Duration
    }

    private static let window = Duration.seconds(InputEchoRTT.windowSeconds)
    private var pending: [UInt64: ContinuousClock.Instant] = [:]
    private var samples: [UInt64: Sample] = [:]
    private var echoedThrough: UInt64?
    private var nextPrune: ContinuousClock.Instant?

    mutating func beginSend(_ id: UInt64, at now: ContinuousClock.Instant) {
        // Amortize cleanup so it doesn't scan both windows for each input event.
        if nextPrune.map({ now >= $0 }) ?? true {
            if let echoedThrough {
                // Host echoes are ordered, so a later echo retires skipped earlier IDs.
                pending = pending.filter { $0.key > echoedThrough }
                self.echoedThrough = nil
            }
            samples = samples.filter { $0.value.receivedAt.duration(to: now) <= Self.window }
            nextPrune = now.advanced(by: .seconds(1))
        }
        pending[id] = now
    }

    mutating func rejectSend(_ id: UInt64) {
        pending.removeValue(forKey: id)
        samples.removeValue(forKey: id)
    }

    mutating func receive(_ id: UInt64, at now: ContinuousClock.Instant) {
        guard let sentAt = pending.removeValue(forKey: id) else { return }
        let rtt = sentAt.duration(to: now)
        guard rtt >= .zero else { return }
        echoedThrough = max(echoedThrough ?? id, id)
        samples[id] = Sample(receivedAt: now, rtt: rtt)
    }

    func summary(at now: ContinuousClock.Instant) -> InputEchoRTT? {
        var total = Duration.zero
        var maximum = Duration.zero
        var count = 0
        for sample in samples.values where sample.receivedAt.duration(to: now) <= Self.window {
            total += sample.rtt
            maximum = max(maximum, sample.rtt)
            count += 1
        }
        guard count > 0 else { return nil }
        return InputEchoRTT(average: total / count, maximum: maximum)
    }
}
