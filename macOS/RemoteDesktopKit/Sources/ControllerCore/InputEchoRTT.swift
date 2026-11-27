import RemoteCore

public struct InputEchoRTT {
    public static let windowSeconds = 5

    public let average: Duration
    public let maximum: Duration
}

struct InputEchoTracker {
    private struct PendingSend {
        let id: UInt64
        let sentAt: ContinuousClock.Instant
        let mayEchoOutOfOrder: Bool
    }

    private struct Sample {
        let receivedAt: ContinuousClock.Instant
        let rtt: Duration
    }

    private enum SynchronousResult {
        case echo(ContinuousClock.Instant)
        case notExecuted
    }

    private static let window = Duration.seconds(InputEchoRTT.windowSeconds)
    private static let pendingLifetime = Duration.seconds(10)
    private static let pendingLimit = 1_024
    private var sending: (input: PendingSend, result: SynchronousResult?)?
    private var pending: ArraySlice<PendingSend> = []
    private var samples: ArraySlice<Sample> = []

    mutating func beginSend(_ message: InputMessage, at now: ContinuousClock.Instant) {
        discardExpiredSends(at: now)
        let mayEchoOutOfOrder = if case .up = message.action { true } else { false }
        sending = (PendingSend(id: message.eventID, sentAt: now, mayEchoOutOfOrder: mayEchoOutOfOrder), nil)
    }

    mutating func finishSend(accepted: Bool) {
        guard let sending else { return }
        self.sending = nil
        guard accepted else { return }
        if case .notExecuted = sending.result { return }
        if pending.count == Self.pendingLimit { pending.removeFirst() }
        if pending.startIndex >= Self.pendingLimit { pending = Array(pending)[...] }
        pending.append(sending.input)
        if case .echo(let echoedAt) = sending.result {
            receive(sending.input.id, at: echoedAt)
        }
    }

    mutating func discardUnexecuted(_ id: UInt64) {
        if sending?.input.id == id {
            if sending?.result == nil { sending?.result = .notExecuted }
            return
        }
        // A failure can arrive while an earlier release is still being retried.
        if let index = pending.lastIndex(where: { $0.id == id }) {
            pending.remove(at: index)
        }
    }

    mutating func receive(_ id: UInt64, at now: ContinuousClock.Instant) {
        discardExpiredSends(at: now)
        if sending?.input.id == id {
            // Apply synchronous echoes only after the adapter accepts the send.
            if sending?.result == nil { sending?.result = .echo(now) }
            return
        }
        guard let newest = pending.last, id <= newest.id,
              let index = pending.firstIndex(where: { $0.id >= id }), pending[index].id == id else { return }
        let sent = pending[index]
        if index == pending.startIndex {
            pending.removeFirst()
        } else {
            // A deferred mouse-up may succeed after the host echoes newer input.
            let earlierMouseUps = pending[..<index].filter(\.mayEchoOutOfOrder)
            pending.replaceSubrange(pending.startIndex...index, with: earlierMouseUps)
        }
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
        while let oldest = pending.first, oldest.sentAt.duration(to: now) > Self.pendingLifetime {
            pending.removeFirst()
        }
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
