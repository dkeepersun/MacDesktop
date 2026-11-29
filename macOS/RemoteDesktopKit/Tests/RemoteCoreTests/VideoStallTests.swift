import Foundation
import RemoteCore
import Testing

/// Plays frames into the controller's stall monitor: 90 kHz RTP timestamps as the host captured them,
/// arrival times as the controller rendered them, and one statistics read per second.
private struct StallTimeline {
    let monitor = VideoStallMonitor()
    let start = ContinuousClock.now
    var now = Duration.zero
    // Close to the 32-bit limit, so the RTP clock wraps during the longer timelines.
    var rtp: UInt32 = 4_294_000_000
    var packetsLost = 0.0
    var nextRead = Duration.seconds(1)

    mutating func advance(to time: Duration) {
        while nextRead <= time {
            now = nextRead
            _ = monitor.read(packetsLost: packetsLost)
            nextRead += .seconds(1)
        }
        now = time
    }

    /// Delivers a frame the host captured `captured` after the previous one, `received` after the previous arrival.
    mutating func frame(captured: Duration, received: Duration) {
        advance(to: now + received)
        let ticks = captured / .milliseconds(1) * 90
        rtp &+= UInt32(ticks.rounded())
        monitor.frame(rtpTimestamp: rtp, at: start + now)
    }

    mutating func stream(for duration: Duration) {
        let frames = Int(duration / .milliseconds(16))
        for _ in 0..<frames { frame(captured: .milliseconds(16), received: .milliseconds(16)) }
    }

    mutating func stalls() -> VideoStalls {
        advance(to: now + .seconds(1))
        return monitor.read(packetsLost: packetsLost)
    }
}

@Test func stillSharedDisplayForTenSecondsIsNotAStall() {
    var timeline = StallTimeline()
    timeline.stream(for: .seconds(2))
    // The host stops sending while the screen is still. About a second later it refines the last picture once.
    timeline.frame(captured: .seconds(1), received: .seconds(1))
    timeline.frame(captured: .seconds(9), received: .seconds(9))
    timeline.stream(for: .seconds(1))
    #expect(timeline.stalls() == VideoStalls(count: 0, duration: .zero))
}

@Test func framesTheHostSentLateAreCountedAsAStall() {
    var timeline = StallTimeline()
    timeline.stream(for: .seconds(2))
    // The host kept capturing every 16 ms, but its next frame arrived 500 ms after the last one.
    timeline.frame(captured: .milliseconds(16), received: .milliseconds(500))
    timeline.stream(for: .seconds(1))
    #expect(timeline.stalls() == VideoStalls(count: 1, duration: .milliseconds(484)))
}

@Test func framesLostOnTheWayAreCountedAsAStall() {
    var timeline = StallTimeline()
    timeline.stream(for: .seconds(2))
    // The host keeps sending for two seconds but nothing arrives. When packets flow again, the controller
    // learns how many were lost, and the next picture is the key frame the host sent after the outage.
    timeline.advance(to: timeline.now + .milliseconds(1_900))
    timeline.packetsLost += 180
    timeline.frame(captured: .seconds(2), received: .milliseconds(100))
    timeline.stream(for: .seconds(1))
    #expect(timeline.stalls() == VideoStalls(count: 1, duration: .seconds(2)))
    #expect(timeline.stalls() == VideoStalls(count: 1, duration: .seconds(2)))
}

@Test func aFewPacketsLostAroundAStillPeriodAreNotAStall() {
    var timeline = StallTimeline()
    timeline.stream(for: .milliseconds(1_504))
    // The end of a drag loses two packets, and the first frame after nine still seconds loses one more.
    timeline.packetsLost += 2
    timeline.stream(for: .milliseconds(496))
    timeline.advance(to: timeline.now + .milliseconds(8_990))
    timeline.packetsLost += 1
    timeline.frame(captured: .seconds(9), received: .milliseconds(10))
    timeline.stream(for: .seconds(1))
    #expect(timeline.stalls() == VideoStalls(count: 0, duration: .zero))
}

@Test func shortFrameGapsAreNotStalls() {
    var timeline = StallTimeline()
    timeline.stream(for: .seconds(1))
    timeline.frame(captured: .milliseconds(16), received: .milliseconds(140))
    timeline.packetsLost += 3
    timeline.frame(captured: .milliseconds(140), received: .milliseconds(140))
    timeline.stream(for: .seconds(1))
    #expect(timeline.stalls() == VideoStalls(count: 0, duration: .zero))
}
