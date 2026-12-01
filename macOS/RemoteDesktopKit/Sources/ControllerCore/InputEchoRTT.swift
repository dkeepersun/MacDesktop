import RemoteCore

public struct InputEchoRTT {
    public static let windowSeconds = 5

    public let average: Duration
    public let maximum: Duration
    /// Time the controller spent handing the input to the data channel.
    public let sendAverage: Duration
    /// Time the echo waited for the controller's main thread. Nil when the adapter reports no delivery time.
    public let queueAverage: Duration?
}

struct InputEchoTracker {
    private struct PendingSend {
        let id: UInt64
        let sentAt: ContinuousClock.Instant
        var sendDuration = Duration.zero
        let mayEchoOutOfOrder: Bool
    }

    private struct Sample {
        let receivedAt: ContinuousClock.Instant
        let rtt: Duration
        let send: Duration
        let queue: Duration?
    }

    private enum SynchronousResult {
        case echo(ContinuousClock.Instant, deliveredAt: ContinuousClock.Instant?)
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

    mutating func finishSend(accepted: Bool, at now: ContinuousClock.Instant) {
        guard var sending else { return }
        self.sending = nil
        guard accepted else { return }
        if case .notExecuted = sending.result { return }
        sending.input.sendDuration = sending.input.sentAt.duration(to: now)
        if pending.count == Self.pendingLimit { pending.removeFirst() }
        if pending.startIndex >= Self.pendingLimit { pending = Array(pending)[...] }
        pending.append(sending.input)
        if case let .echo(echoedAt, deliveredAt) = sending.result {
            receive(sending.input.id, at: echoedAt, deliveredAt: deliveredAt)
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

    /// `deliveredAt` is when the data channel delivered the echo, before it waited for the main thread.
    mutating func receive(_ id: UInt64, at now: ContinuousClock.Instant, deliveredAt: ContinuousClock.Instant?) {
        discardExpiredSends(at: now)
        if sending?.input.id == id {
            // Apply synchronous echoes only after the adapter accepts the send.
            if sending?.result == nil { sending?.result = .echo(now, deliveredAt: deliveredAt) }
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
        let queue = deliveredAt.map { min(max(.zero, $0.duration(to: now)), rtt) }
        samples.append(Sample(receivedAt: now, rtt: rtt, send: min(sent.sendDuration, rtt), queue: queue))
    }

    private mutating func discardExpiredSends(at now: ContinuousClock.Instant) {
        while let oldest = pending.first, oldest.sentAt.duration(to: now) > Self.pendingLifetime {
            pending.removeFirst()
        }
    }

    /// The round trips that `summary` covers, newest first.
    func roundTrips(at now: ContinuousClock.Instant) -> [Duration] {
        recentSamples(at: now).map(\.rtt)
    }

    private func recentSamples(at now: ContinuousClock.Instant) -> some Sequence<Sample> {
        samples.reversed().prefix { $0.receivedAt.duration(to: now) <= Self.window }
    }

    func summary(at now: ContinuousClock.Instant) -> InputEchoRTT? {
        var total = Duration.zero
        var maximum = Duration.zero
        var send = Duration.zero
        var queue = Duration.zero
        var queued = 0
        var count = 0
        for sample in recentSamples(at: now) {
            total += sample.rtt
            maximum = max(maximum, sample.rtt)
            send += sample.send
            if let wait = sample.queue {
                queue += wait
                queued += 1
            }
            count += 1
        }
        guard count > 0 else { return nil }
        return InputEchoRTT(average: total / count, maximum: maximum, sendAverage: send / count,
                            queueAverage: queued > 0 ? queue / queued : nil)
    }
}
