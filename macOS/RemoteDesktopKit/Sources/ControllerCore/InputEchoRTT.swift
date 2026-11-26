public struct InputEchoRTT {
    public static let windowSeconds = 5
    // At 60 moves per second this retains about 68 seconds of continuous motion.
    public static let pendingEventLimit = 4_096

    public let average: Duration
    public let maximum: Duration
}

struct InputEchoTracker {
    private struct Pending {
        let id: UInt64
        let sentAt: ContinuousClock.Instant
    }

    private struct Sample {
        let receivedAt: ContinuousClock.Instant
        let rtt: Duration
    }

    private static let window = Duration.seconds(InputEchoRTT.windowSeconds)
    private var pending = [Pending?](repeating: nil, count: InputEchoRTT.pendingEventLimit)
    private var sending: (input: Pending, echoedAt: ContinuousClock.Instant?)?
    private var samples: ArraySlice<Sample> = []
    private var echoedThrough: UInt64 = 0

    mutating func beginSend(_ id: UInt64, at now: ContinuousClock.Instant) {
        sending = (Pending(id: id, sentAt: now), nil)
    }

    mutating func finishSend(accepted: Bool) {
        guard let sending else { return }
        self.sending = nil
        guard accepted else { return }
        let id = sending.input.id
        pending[Self.slot(for: id)] = sending.input
        if let echoedAt = sending.echoedAt { receive(id, at: echoedAt) }
    }

    mutating func receive(_ id: UInt64, at now: ContinuousClock.Instant) {
        // A matched echo retires earlier IDs on the ordered channel.
        guard id > echoedThrough else { return }
        if sending?.input.id == id {
            // An adapter can echo synchronously. Commit the sample only if the send succeeds.
            if sending?.echoedAt == nil { sending?.echoedAt = now }
            return
        }
        let slot = Self.slot(for: id)
        guard let input = pending[slot], input.id == id else { return }
        let rtt = input.sentAt.duration(to: now)
        guard rtt >= .zero else { return }
        pending[slot] = nil
        echoedThrough = id
        while let oldest = samples.first, oldest.receivedAt.duration(to: now) > Self.window {
            samples.removeFirst()
        }
        // Reclaim the retained prefix once it is larger than the live samples.
        if samples.startIndex > samples.count { samples = Array(samples)[...] }
        samples.append(Sample(receivedAt: now, rtt: rtt))
    }

    private static func slot(for id: UInt64) -> Int {
        // Successful sends have consecutive IDs. Each new ID reuses the oldest slot.
        Int(id % UInt64(InputEchoRTT.pendingEventLimit))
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
