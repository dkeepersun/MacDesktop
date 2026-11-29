import Synchronization

/// Times the controller showed an old picture although the host had already sent a newer one.
public struct VideoStalls: Equatable, Sendable {
    public let count: Int
    public let duration: Duration

    public init(count: Int, duration: Duration) {
        self.count = count
        self.duration = duration
    }
}

/// Watches the decoded frames of the shared display.
///
/// A still screen sends no frames, so a gap between frames is a stall only when the host captured
/// something in between. The RTP timestamps show how far apart the host captured two frames:
/// a gap longer than that means frames arrived late. A gap that matches the host's own spacing is
/// either a still screen or frames lost on the way; only lost packets tell the two apart. Key frame
/// requests do not: WebRTC also sends them when a still screen has sent nothing for three seconds.
package final class VideoStallMonitor: Sendable {
    private struct State {
        struct Gap {
            let duration: Duration
            let lostBefore: Double?
        }

        var last: (rtpTimestamp: UInt32, at: ContinuousClock.Instant)?
        var count = 0
        var duration = Duration.zero
        var unresolved: [Gap] = []
        // Cumulative lost packets from the latest statistics read, and from the read before the latest frame.
        var lost: Double?
        var lostBeforeLastFrame: Double?
    }

    // WebRTC counts a freeze once a frame is 150 ms later than the average frame interval.
    package static let threshold = Duration.milliseconds(150)
    private static let unresolvedLimit = 64
    private let state = Mutex(State())

    package init() {}

    package func reset() {
        state.withLock { $0 = State() }
    }

    package func frame(rtpTimestamp: UInt32, at now: ContinuousClock.Instant) {
        state.withLock { state in
            defer {
                state.last = (rtpTimestamp, now)
                state.lostBeforeLastFrame = state.lost
            }
            guard let last = state.last else { return }
            let gap = last.at.duration(to: now)
            guard gap >= Self.threshold else { return }
            // The 90 kHz video clock wraps every 13 hours; the wrapping difference stays correct.
            let captured = Duration.nanoseconds(Int64(rtpTimestamp &- last.rtpTimestamp) * 1_000_000 / 90)
            let late = gap - captured
            if late >= Self.threshold {
                state.count += 1
                state.duration += late
            } else {
                if state.unresolved.count == Self.unresolvedLimit { state.unresolved.removeFirst() }
                state.unresolved.append(State.Gap(duration: gap, lostBefore: state.lostBeforeLastFrame))
            }
        }
    }

    /// Records the cumulative lost video packets from a statistics read and returns the stalls so far.
    package func read(packetsLost: Double?) -> VideoStalls {
        state.withLock { state in
            if let packetsLost {
                for gap in state.unresolved {
                    // Packets lost after the frame before the gap were frames the host sent.
                    guard let before = gap.lostBefore, packetsLost > before else { continue }
                    state.count += 1
                    state.duration += gap.duration
                }
                state.unresolved = []
                state.lost = packetsLost
            }
            return VideoStalls(count: state.count, duration: state.duration)
        }
    }
}
