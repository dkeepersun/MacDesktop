public struct InputEchoRTT {
    public static let windowSeconds = 5

    public let average: Duration
    public let maximum: Duration
}

struct InputEchoTracker {
    private struct PendingSend {
        let id: UInt64
        let sentAt: ContinuousClock.Instant
    }

    private struct Sample {
        let receivedAt: ContinuousClock.Instant
        let rtt: Duration
    }

    private static let window = Duration.seconds(InputEchoRTT.windowSeconds)
    private static let pendingLifetime = Duration.seconds(10)
    private var sending: (input: PendingSend, echoedAt: ContinuousClock.Instant?)?
    private var pending = Array<PendingSend?>(repeating: nil, count: 1_024)
    private var pendingHead = 0
    private var pendingCount = 0
    private var samples: ArraySlice<Sample> = []

    mutating func beginSend(_ id: UInt64, at now: ContinuousClock.Instant) {
        discardExpiredSends(at: now)
        sending = (PendingSend(id: id, sentAt: now), nil)
    }

    mutating func finishSend(accepted: Bool) {
        guard let sending else { return }
        self.sending = nil
        guard accepted else { return }
        if pendingCount == pending.count { removeOldestPending() }
        pending[(pendingHead + pendingCount) % pending.count] = sending.input
        pendingCount += 1
        if let echoedAt = sending.echoedAt {
            receive(sending.input.id, at: echoedAt)
        }
    }

    mutating func receive(_ id: UInt64, at now: ContinuousClock.Instant) {
        discardExpiredSends(at: now)
        if sending?.input.id == id {
            // Apply synchronous echoes only after the adapter accepts the send.
            if sending?.echoedAt == nil { sending?.echoedAt = now }
            return
        }
        // An echo for an unsent ID must not retire pending input.
        guard pendingCount > 0,
              let newest = pending[(pendingHead + pendingCount - 1) % pending.count],
              id <= newest.id else { return }
        // The ordered channel only echoes executed input. A later ID retires any gaps.
        while let oldest = pending[pendingHead], oldest.id < id {
            removeOldestPending()
        }
        guard let sent = pending[pendingHead], sent.id == id else { return }
        removeOldestPending()
        let rtt = sent.sentAt.duration(to: now)
        guard rtt >= .zero else { return }
        while let oldest = samples.first, oldest.receivedAt.duration(to: now) > Self.window {
            samples.removeFirst()
        }
        // Reclaim the retained prefix once it is larger than the live samples.
        if samples.startIndex > samples.count { samples = Array(samples)[...] }
        samples.append(Sample(receivedAt: now, rtt: rtt))
    }

    private mutating func discardExpiredSends(at now: ContinuousClock.Instant) {
        while let oldest = pending[pendingHead], oldest.sentAt.duration(to: now) > Self.pendingLifetime {
            removeOldestPending()
        }
    }

    private mutating func removeOldestPending() {
        pending[pendingHead] = nil
        pendingHead = (pendingHead + 1) % pending.count
        pendingCount -= 1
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
