import RemoteCore

/// Collects the host's part of each input echo until the next diagnostics sample.
struct HostInputTimingWindow {
    private struct Execution {
        let receivedAt: ContinuousClock.Instant?
        let startedAt: ContinuousClock.Instant
        let injectedAt: ContinuousClock.Instant
    }

    // Echoes normally follow at once; deferred echoes only wait while the channel is backed up.
    private static let awaitingLimit = 256
    private var awaiting: [UInt64: Execution] = [:]
    private var echoes = 0
    private var queued = 0
    private var queue = Duration.zero
    private var inject = Duration.zero
    private var echo = Duration.zero
    private var maximum = Duration.zero

    mutating func executed(
        _ eventID: UInt64, receivedAt: ContinuousClock.Instant?, startedAt: ContinuousClock.Instant,
        injectedAt: ContinuousClock.Instant
    ) {
        if awaiting.count >= Self.awaitingLimit { awaiting.removeAll() }
        awaiting[eventID] = Execution(receivedAt: receivedAt, startedAt: startedAt, injectedAt: injectedAt)
    }

    mutating func echoSent(_ eventID: UInt64, at sentAt: ContinuousClock.Instant) {
        guard let execution = awaiting.removeValue(forKey: eventID) else { return }
        echoes += 1
        if let receivedAt = execution.receivedAt {
            queued += 1
            queue += receivedAt.duration(to: execution.startedAt)
        }
        inject += execution.startedAt.duration(to: execution.injectedAt)
        echo += execution.injectedAt.duration(to: sentAt)
        maximum = max(maximum, (execution.receivedAt ?? execution.startedAt).duration(to: sentAt))
    }

    mutating func reset() { self = Self() }

    /// Returns the interval's timing and starts the next interval.
    mutating func take() -> HostInputTiming? {
        defer {
            echoes = 0
            queued = 0
            queue = .zero
            inject = .zero
            echo = .zero
            maximum = .zero
        }
        guard echoes > 0 else { return nil }
        return HostInputTiming(
            echoes: echoes, queueMilliseconds: queued > 0 ? Self.milliseconds(queue / queued) : nil,
            injectMilliseconds: Self.milliseconds(inject / echoes), echoMilliseconds: Self.milliseconds(echo / echoes),
            maximumMilliseconds: Self.milliseconds(maximum)
        )
    }

    // Hundredths of a millisecond keep the diagnostics frame well under its 1 KB limit.
    private static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return ((Double(seconds) * 1_000 + Double(attoseconds) / 1e15) * 100).rounded() / 100
    }
}
