import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
@testable import HostCore
import RemoteCore
import ScreenCaptureKit
import Synchronization
import Testing
@Test(
    .timeLimit(.minutes(1)),
    .enabled(if: ProcessInfo.processInfo.environment["CODEX_SANDBOX"] != "seatbelt",
             "VideoToolbox cannot create a compression session in the Codex sandbox")
)
@MainActor func sharedDisplayTextBecomesClearAtConnectionAndAfterThirtySecondsIdle() async throws {
    let host = try WebRTCSessionFactory.monitoringHostEncoder().makePeer(iceServers: [], codec: .h264)
    let controller = try WebRTCSessionFactory(video: WebRTCVideo()).makePeer(iceServers: [], codec: .h264)
    defer { host.close(); controller.close() }

    let capture = ScreenCaptureKitDisplay()
    let sink = try host.addSharedDisplayTrack(configuration: .lan)
    let timeline = EncoderTimelineSink(sink)
    let output = capture.makeStreamOutput(sendingTo: timeline)
    let first = try smallTextPage(dark: false)
    let second = try smallTextPage(dark: true)
    // The refinement cadence depends only on the capture queue, never on how fast the test reads statistics.
    let feed = CaptureQueueFeed(output: output, idle: try screenSample(.idle, at: .invalid))
    defer { feed.stop() }

    func submit(_ pixels: CVPixelBuffer) throws {
        let timestamp = CMTime(value: Int64(DispatchTime.now().uptimeNanoseconds), timescale: 1_000_000_000)
        feed.deliver(try screenSample(.complete, at: timestamp, image: pixels))
    }

    try submit(first)
    try host.createDataChannel(label: "input")
    var established: ContinuousClock.Instant?
    controller.onInput = { event in
        if case .opened = event { established = .now }
    }
    try await controller.setRemoteDescription(host.makeOffer(), type: .offer)
    try await host.setRemoteDescription(controller.makeAnswer(), type: .answer)
    let hostICE = Task { for await candidate in host.localCandidates { try await controller.addRemoteCandidate(candidate) } }
    let controllerICE = Task { for await candidate in controller.localCandidates { try await host.addRemoteCandidate(candidate) } }
    defer { hostICE.cancel(); controllerICE.cancel() }

    let connectDeadline = ContinuousClock.now + .seconds(8)
    while established == nil, ContinuousClock.now < connectDeadline {
        try await Task.sleep(for: .milliseconds(17))
    }
    let connectedAt = try #require(established)

    // DKS-482 refines an image at most eight times, not counting refinements the encoder made coarser, of which
    // DKS-489 saw up to three under load. With its first frame, an image is clear within twelve encoded frames.
    let clearFrameLimit = 12

    // Event-driven: the controller records when it decoded the first clear frame, however late the test reads its
    // statistics. Waiting past the budget only reports how late the image became clear, or that the host stopped
    // refining before it was. `firstFrame` counts the frames encoded before the image.
    func waitForClearFrame(
        since start: ContinuousClock.Instant, firstFrame: Int, budget: Duration,
        previousMeasurement: ContinuousClock.Instant? = nil
    ) async throws {
        let waitLimit = Duration.seconds(5)
        var previous = -1.0
        var observed: [String] = []
        while ContinuousClock.now < start + waitLimit {
            let report = await controller.readStatistics()
            if let video = report.inboundVideo, let frames = video.framesDecoded,
               let quality = report.decodedVideoQuality,
               let measuredFrom = quality.measuredFrom, measuredFrom != previousMeasurement {
                // WebRTC can report the decoded frame size a moment after the decoder callback records clarity.
                if let measuredDuration = quality.clarityDuration, let width = video.frameWidth,
                   let height = video.frameHeight {
                    let decodedAt = measuredFrom + measuredDuration
                    let wallTimeToDecode = max(.zero, start.duration(to: decodedAt))
                    let encodedUntilClear = timeline.framesUntilClear(from: firstFrame)
                    if let previousMeasurement {
                        #expect(measuredFrom > previousMeasurement)
                        #expect(decodedAt >= start)
                    }
                    #expect(encodedUntilClear.map { $0 <= clearFrameLimit } == true,
                            "Host frames: \(timeline.describe(since: start))")
                    #expect(wallTimeToDecode <= budget, "Host frames: \(timeline.describe(since: start))")
                    #expect(measuredDuration >= .zero && measuredDuration <= budget)
                    #expect(width == 1920 && height == 1080)
                    print("DKS-268 clarity: QP=\(quality.qp), mean QP=\(quality.averageQP), "
                          + "frames=\(encodedUntilClear.map(String.init) ?? "?"), receiver=\(measuredDuration), "
                          + "estimated=\(quality.isClarityDurationEstimated), capture-to-decode=\(wallTimeToDecode)")
                    return
                }
                if frames > previous {
                    observed.append("\(start.duration(to: .now)): frames=\(frames) QP=\(quality.qp) "
                                    + "mean=\(quality.averageQP) \(video.frameWidth ?? 0)x\(video.frameHeight ?? 0)")
                    previous = frames
                }
            }
            try await Task.sleep(for: .milliseconds(17))
        }
        let encoder = await host.readStatistics().outboundVideo
        Issue.record("""
            No decoded 1080p frame below QP 28 within \(waitLimit); decoded: \(observed.joined(separator: "; ")); \
            encoder target=\(encoder?.targetBitrate ?? -1) bit/s, \
            limitation=\(encoder?.qualityLimitationReason ?? "?"), encoded=\(encoder?.framesEncoded ?? -1), \
            sent=\(encoder?.framesSent ?? -1), encode time=\(encoder?.totalEncodeTime ?? -1) s; \
            host frames: \(timeline.describe(since: start)); capture queue: \(feed.describe(since: start))
            """)
    }

    // DKS-268 aims for one second, but under load WebRTC can drop refinements before encoding them, and after five
    // in a row the host backs off for a second as if the encoder were suspended. dk's ruling on DKS-527 leaves the
    // one second to manual checks and allows two here; the time is printed. The image is captured before the
    // connection, as in DKS-564, where the host left the QP of the first frame sent out of its clarity average.
    try await waitForClearFrame(since: connectedAt, firstFrame: 0, budget: .seconds(2))

    // Allow the initial refinement, then clock thirty seconds of the settled screen.
    try await Task.sleep(for: .seconds(2))
    #expect(sink.confirmsRefinementDelivery)
    let beforeIdleReport = await host.readStatistics()
    let beforeIdle = try #require(beforeIdleReport.outboundVideo)
    try await Task.sleep(for: .seconds(30))
    let afterIdleReport = await host.readStatistics()
    let afterIdle = try #require(afterIdleReport.outboundVideo)
    let sent = try #require(afterIdle.framesSent)
    #expect(sent > 0 && sent == beforeIdle.framesSent)
    let idleSeconds = afterIdle.timestampSeconds - beforeIdle.timestampSeconds
    let bytes = try #require(afterIdle.bytesSent) - (try #require(beforeIdle.bytesSent))
    let bitrate = bytes * 8 / idleSeconds
    // Bandwidth probes, RTCP and data channels count only toward the whole candidate pair.
    let pairBytes = try #require(afterIdleReport.selectedCandidatePair?.bytesSent)
        - (try #require(beforeIdleReport.selectedCandidatePair?.bytesSent))
    let pairBitrate = pairBytes * 8 / idleSeconds
    print("DKS-268 idle video payload=\(bitrate) bit/s, all traffic on the ICE pair=\(pairBitrate) bit/s, "
          + "encoder target=\(afterIdle.targetBitrate ?? -1) bit/s")
    #expect(bitrate >= 0 && bitrate < 500_000)
    #expect(pairBitrate >= bitrate && pairBitrate < 500_000)

    let beforeChange = await controller.readStatistics()
    let startupMeasurement = try #require(beforeChange.decodedVideoQuality?.measuredFrom)
    let framesBeforeChange = timeline.encodedFrames
    let changedAt = ContinuousClock.now
    try submit(second)
    try await waitForClearFrame(since: changedAt, firstFrame: framesBeforeChange, budget: .milliseconds(500),
                                previousMeasurement: startupMeasurement)
    // DKS-256 counts a gap as a stall only when the host captured something during it, not the still period.
    let stalls = try #require(await controller.readStatistics().inboundVideo?.stalls)
    #expect(stalls.duration < .seconds(1), "\(stalls)")
}

// Records when each frame reached WebRTC and when the encoder produced it, with its QP, so a failure shows whether
// the host stopped refining, WebRTC dropped refinements before encoding them, or the controller decoded late.
private final class EncoderTimelineSink: SharedDisplayVideoSink {
    private struct Event {
        let at: ContinuousClock.Instant
        let text: String
    }
    private let sink: any SharedDisplayVideoSink
    private let events = Mutex<[Event]>([])
    // In encoding order: WebRTC's H.264 encoder reports frames serially.
    private let encodedQPs = Mutex<[Int?]>([])
    private let submissions = Mutex(0)
    private let rejected = Mutex<[ContinuousClock.Instant]>([])
    // A capture call that has not returned yet: WebRTC holds the capture queue.
    private let inCapture = Mutex<(index: Int, since: ContinuousClock.Instant)?>(nil)
    var confirmsRefinementDelivery: Bool { sink.confirmsRefinementDelivery }
    var encodedFrames: Int { encodedQPs.withLock { $0.count } }

    init(_ sink: any SharedDisplayVideoSink) { self.sink = sink }

    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions) -> Bool {
        let index = submissions.withLock {
            $0 += 1
            return $0
        }
        let submittedAt = ContinuousClock.now
        let onEncoded: @Sendable (Int?) -> Void = { qp in
            let text = "encoded #\(index) QP \(qp.map(String.init) ?? "?")"
            self.encodedQPs.withLock { $0.append(qp) }
            self.events.withLock { $0.append(Event(at: .now, text: text)) }
            options.onEncoded?(qp)
        }
        let wrapped = SharedDisplayFrameOptions(refinementAge: options.refinementAge,
                                                forceKeyFrame: options.forceKeyFrame,
                                                onEncoded: onEncoded, onDelivered: options.onDelivered)
        inCapture.withLock { $0 = (index, submittedAt) }
        let accepted = sink.capture(buffer, timestampNanoseconds: timestampNanoseconds, options: wrapped)
        inCapture.withLock { $0 = nil }
        guard accepted else {
            rejected.withLock { $0.append(submittedAt) }
            return false
        }
        let text = "submitted #\(index)\(options.forceKeyFrame ? " key" : "")"
        events.withLock { $0.append(Event(at: submittedAt, text: text)) }
        return true
    }

    // Counts the frames encoded from `first` on until the image is clear by the rule the host and the controller
    // share, or nil while it is not.
    func framesUntilClear(from first: Int) -> Int? {
        var previous: Int?
        for (offset, qp) in encodedQPs.withLock({ Array($0.dropFirst(first)) }).enumerated() {
            guard let qp else { return nil }
            if SharedDisplayClarity.isClear(averageQP: SharedDisplayClarity.averageQP(previous: previous, newest: qp)) {
                return offset + 1
            }
            previous = qp
        }
        return nil
    }

    private static func offset(_ instant: ContinuousClock.Instant, from start: ContinuousClock.Instant) -> String {
        let (seconds, attoseconds) = start.duration(to: instant).components
        return String(format: "%+.0f ms", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
    }

    func describe(since start: ContinuousClock.Instant) -> String {
        let lines = events.withLock { $0 }.sorted { $0.at < $1.at }.map { event in
            Self.offset(event.at, from: start) + " " + event.text
        }
        let rejected = rejected.withLock { $0 }
        let rejections = "\(rejected.count) rejected (not connected), last at "
            + (rejected.last.map { Self.offset($0, from: start) } ?? "-")
        let pending = inCapture.withLock { $0 }.map {
            "; #\($0.index) still inside WebRTC's capture since \(Self.offset($0.since, from: start))"
        } ?? ""
        return rejections + pending + "; " + lines.joined(separator: "; ")
    }
}

// Like ScreenCaptureKit, delivers every sample on the output's queue and an idle sample each display frame.
private final class CaptureQueueFeed: Sendable {
    private static let displayFrameInterval = DispatchTimeInterval.microseconds(16_667)
    private let output: DisplayStreamOutput
    private let timer: DispatchSourceTimer
    private let idleSamples = Mutex<(count: Int, last: ContinuousClock.Instant?)>((0, nil))

    init(output: DisplayStreamOutput, idle: CMSampleBuffer) {
        self.output = output
        timer = DispatchSource.makeTimerSource(queue: output.queue)
        nonisolated(unsafe) let idle = idle
        timer.setEventHandler { [weak self] in
            self?.idleSamples.withLock { $0 = ($0.count + 1, .now) }
            output.receiveScreenSample(idle)
        }
        timer.schedule(deadline: .now(), repeating: Self.displayFrameInterval, leeway: .milliseconds(1))
        timer.resume()
    }

    func deliver(_ sample: CMSampleBuffer) {
        nonisolated(unsafe) let sample = sample
        output.queue.async { [output] in output.receiveScreenSample(sample) }
    }

    func stop() { timer.cancel() }

    // Whether the capture queue kept delivering idle samples, which is when the host refines.
    func describe(since start: ContinuousClock.Instant) -> String {
        let (count, last) = idleSamples.withLock { $0 }
        let lastAt = last.map { start.duration(to: $0) }
        return "\(count) idle samples, the last \(lastAt.map { "\($0)" } ?? "never") after the start"
    }
}

private func smallTextPage(dark: Bool) throws -> CVPixelBuffer {
    let width = 1920
    let height = 1080
    var pixels: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     nil, &pixels) == kCVReturnSuccess)
    let buffer = try #require(pixels)
    try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
    let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
    memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
    let context = try #require(CGContext(
        data: luma, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
    ))
    context.setFillColor(gray: dark ? 0.13 : 0.9, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Menlo" as CFString, 13, nil)
    let foreground = CGColor(gray: dark ? 0.88 : 0.1, alpha: 1)
    for column in 0..<2 {
        for row in 0..<48 {
            let text = dark
                ? "Test \(row + 1): remote display session, input channel and packet timestamps."
                : "\(row + 1). Share the display and verify every character at the original resolution."
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): foreground,
            ]))
            context.textPosition = CGPoint(x: 56 + column * 920, y: height - 64 - row * 19)
            CTLineDraw(line, context)
        }
    }
    return buffer
}

@Test @MainActor func screenCaptureCountsTheFirstFrameOfEachStream() throws {
    let clock = CaptureClock()
    let capture = ScreenCaptureKitDisplay()
    let sink = RecordingVideoSink()
    let output = capture.makeStreamOutput(sendingTo: sink, now: clock.now)

    output.receiveScreenSample(try screenSample(.started, at: CMTime(value: 1, timescale: 1)))
    #expect(capture.frameCounts.delivered == 1)
    #expect(sink.timestamps == [1_000_000_000])

    output.receiveScreenSample(try screenSample(.idle, at: .invalid))
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 2, timescale: 1)))
    output.receiveScreenSample(try screenSample(.started, at: .invalid))
    #expect(capture.frameCounts.delivered == 2)
    #expect(capture.frameCounts.idle == 1)
    #expect(sink.timestamps == [1_000_000_000, 2_000_000_000])

    let restarted = capture.makeStreamOutput(sendingTo: sink, now: clock.now)
    restarted.receiveScreenSample(try screenSample(.started, at: .zero))
    #expect(capture.frameCounts.delivered == 3)
    #expect(capture.frameCounts.idle == 1)
    #expect(sink.timestamps == [1_000_000_000, 2_000_000_000, 0])
}

@Test @MainActor func screenCaptureStartsRefiningNewStaticTextWithinTheResumeBudget() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    clock.advance(by: .milliseconds(120))
    output.receiveScreenSample(idle)
    #expect(sink.encodedPixels == [42, 42])
}

@Test @MainActor func screenCaptureRefinesTheLatestStaticFrameThenStops() throws {
    let clock = CaptureClock()
    let capture = ScreenCaptureKitDisplay()
    let sink = RecordingVideoSink()
    let output = capture.makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)

    output.receiveScreenSample(idle)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1)))
    clock.advance(by: .milliseconds(750))
    let latest = try screenSample(.complete, at: CMTime(value: 7, timescale: 4), pixel: 42)
    output.receiveScreenSample(latest)
    clock.advance(by: .milliseconds(89))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_750_000_000])

    sink.acceptsFrames.withLock { $0 = false }
    clock.advance(by: .milliseconds(1))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_750_000_000])

    sink.acceptsFrames.withLock { $0 = true }
    output.receiveScreenSample(idle)
    for _ in 0..<2 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_750_000_000, 1_840_000_000, 1_930_000_000, 2_020_000_000])
    #expect(sink.encodedPixels == [0, 42, 42, 42, 42])
    #expect(sink.refinementAges == [.zero, .zero, .milliseconds(90), .milliseconds(180), .milliseconds(270)])
    #expect(capture.frameCounts.delivered == 2)
}

@Test @MainActor func screenCaptureKeepsRefiningUntilFiveRefinementsAreEncodedWhenTheEncoderQueueDropsTwo() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.encoderQueueDrops.withLock { $0 = [3, 5] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<10 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_090_000_000, 1_180_000_000, 1_270_000_000,
                                1_360_000_000, 1_450_000_000, 1_540_000_000, 1_630_000_000])
    #expect(sink.encodedPixels == [42, 42, 42, 42, 42, 42])
    #expect(sink.keyFrameTimestamps.isEmpty)
}

@Test @MainActor func screenCaptureWaitsOnlyForTheReceiptOfTheNewestEncodedRefinement() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.confirmsDelivery.withLock { $0 = true }
    // The fifth refinement is still encoding when the next idle frame arrives, and WebRTC drops that next one.
    sink.slowEncodes.withLock { $0 = [6] }
    sink.encoderQueueDrops.withLock { $0 = [7] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<6 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(sink.timestamps.count == 7)

    sink.finishEncoding(6)
    for _ in 0..<40 {
        clock.advance(by: .milliseconds(100))
        output.receiveScreenSample(idle)
    }
    #expect(sink.timestamps.count == 7)
    #expect(sink.encodedPixels == [42, 42, 42, 42, 42, 42])
    #expect(sink.keyFrameTimestamps.isEmpty)
}

@Test @MainActor func screenCaptureKeepsRefiningTheFirstStaticFrameUpToEightTimesWhileItsQPStaysHigh() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.encodedQPs.withLock { $0 = [34, 31, 30, 29] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<12 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 1 + 8)
    #expect(sink.timestamps.last == 1_720_000_000)
    #expect(sink.encodedPixels.count == 9)
    #expect(sink.keyFrameTimestamps.isEmpty)
}

// Seen under load in the loopback: after the key frame, WebRTC lowers the target bitrate for a moment and the encoder
// has no budget left, so the next refinements come out coarser than the frame before them (32, 33, 35, 36). They do
// not refine the image and must not use up the eight refinements: the host refines on to (28 + 25) / 2 = 26.5.
@Test @MainActor func screenCaptureDoesNotCountRefinementsTheEncoderMadeCoarserTowardTheLimit() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.encodedQPs.withLock { $0 = [31, 32, 33, 35, 36, 33, 31, 29, 28, 25] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<20 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 1 + 9)
    #expect(sink.timestamps.last == 1_810_000_000)
    #expect(sink.keyFrameTimestamps.isEmpty)
}

// Coarser refinements are still bounded: at most twice the limit in all, then the host stops as before.
@Test @MainActor func screenCaptureStopsAfterSixteenRefinementsWhenEveryRefinementComesOutCoarser() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.encodedQPs.withLock { $0 = Array(30...51) }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<40 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 1 + 16)
}

@Test @MainActor func screenCaptureStopsRefiningOnceTheEncodedQPIsClear() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    // Like the controller, the host averages the two latest frames: (31 + 24) / 2 = 27.5 is below 28.
    sink.encodedQPs.withLock { $0 = [31, 24] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<12 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_090_000_000])
}

@Test @MainActor func screenCaptureCountsTheQPOfTheFirstSubmissionLikeTheController() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    // The controller averages the first frame too: (40 + 20) / 2 = 30 is not clear yet, (20 + 20) / 2 is.
    sink.encodedQPs.withLock { $0 = [40, 20] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<12 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_090_000_000, 1_180_000_000])
}

// DKS-564: the display was static when the controller connected, so the first frame WebRTC accepts is a refresh of
// the image captured before. Its QP counts too, or the host takes 27 alone as clear while the controller decodes
// (31 + 27) / 2 = 29 and the first screen stays blurred.
@Test @MainActor func screenCaptureCountsTheQPOfTheFirstFrameSentAfterConnectionLikeTheController() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.acceptsFrames.withLock { $0 = false }
    sink.encodedQPs.withLock { $0 = [31, 27, 24] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    clock.advance(by: .seconds(2))
    output.receiveScreenSample(idle)

    sink.acceptsFrames.withLock { $0 = true }
    output.receiveScreenSample(idle)
    for _ in 0..<12 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [3_000_000_000, 3_090_000_000, 3_180_000_000])
}

@Test @MainActor func screenCaptureRefinesAChangeAfterIdleUntilItsQPIsClear() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    // The first image is clear after one refinement. The encoder queue drops the change itself, and its
    // refinements alone are 31, then (31 + 30) / 2, 29.5, and 27.5: the older image's 24 must not count.
    sink.encodedQPs.withLock { $0 = [24, 24, 31, 30, 29, 26] }
    sink.encoderQueueDrops.withLock { $0 = [3] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    clock.advance(by: .milliseconds(90))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 2)

    clock.advance(by: .seconds(30))
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 31, timescale: 1), pixel: 43))
    for _ in 0..<12 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 2 + 1 + 4)
    #expect(sink.encodedPixels == [42, 42, 43, 43, 43, 43])
}

@Test @MainActor func screenCaptureRefinesTheStaticFrameAfterICERecoveryUntilItsQPIsClear() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    // (30 + 20) / 2 is clear before the interruption. The resent key frame starts over: 35, then (35 + 31) / 2,
    // 30, 28 (not below 28), and 26.
    sink.encodedQPs.withLock { $0 = [30, 20, 35, 31, 29, 27, 25] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<3 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(sink.timestamps.count == 2)

    output.refreshAfterInterruption()
    // The capture queue still writes the pending frame back after the key frame reaches the sink, so let it
    // finish before this thread sends samples.
    output.queue.sync {}
    for _ in 0..<12 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.keyFrameTimestamps == [1_270_000_000])
    #expect(sink.timestamps.count == 2 + 1 + 4)
}

// Receipts that take longer than the 750 ms minimum timeout lengthen it, including late ones from a resent round.
@Test(arguments: [(Duration.milliseconds(1_000), 0), (.milliseconds(1_500), 1)])
@MainActor func screenCaptureWaitsLongerForReceiptsOnALongRoundTrip(receiptDelay: Duration, resentRounds: Int) throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink(clock: clock)
    sink.confirmsDelivery.withLock { $0 = true }
    sink.receiptDelay.withLock { $0 = receiptDelay }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<2_000 {
        clock.advance(by: .milliseconds(10))
        sink.deliverDueReceipts()
        output.receiveScreenSample(idle)
    }
    #expect(sink.keyFrameTimestamps.count == resentRounds)
    #expect(sink.timestamps.count == 1 + 5 + 3 * resentRounds)
}

@Test @MainActor func screenCaptureWaitsAtMostThreeSecondsForAReceipt() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink(clock: clock)
    sink.confirmsDelivery.withLock { $0 = true }
    sink.receiptDelay.withLock { $0 = .seconds(4) }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<4_000 {
        clock.advance(by: .milliseconds(10))
        sink.deliverDueReceipts()
        output.receiveScreenSample(idle)
    }
    // Each round's receipt comes after its timeout, so all eight resends go out, each 3 s after the previous
    // round's last refinement once the first receipts are measured.
    let keyFrames = sink.keyFrameTimestamps
    #expect(keyFrames.count == 8)
    let gaps = zip(keyFrames, keyFrames.dropFirst()).map { $1 - $0 }
    #expect(gaps.max() == 3_180_000_000)
}

@Test @MainActor func screenCaptureResendsAfterTheMinimumTimeoutWhenReceiptsComeQuickly() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink(clock: clock)
    sink.confirmsDelivery.withLock { $0 = true }
    sink.receiptDelay.withLock { $0 = .milliseconds(50) }
    // The fifth refinement's receipt is lost.
    sink.lostReceipts.withLock { $0 = [6] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<300 {
        clock.advance(by: .milliseconds(10))
        sink.deliverDueReceipts()
        output.receiveScreenSample(idle)
    }
    #expect(sink.keyFrameTimestamps == [1_000_000_000 + 450_000_000 + 750_000_000])
    #expect(sink.timestamps.count == 1 + 5 + 3)
}

@Test @MainActor func screenCaptureResendsAtMostThreeFramesARoundWhileReceiptsStayLostAndTheQPStaysHigh() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.confirmsDelivery.withLock { $0 = true }
    sink.encodedQPs.withLock { $0 = [34] }
    // From the eighth startup refinement on, receipts are lost; the earlier ones arrive at once. Only the first
    // resent key frame gets through, which does not show that its round's refinements did.
    sink.lostReceipts.withLock { $0 = Set(9...100).subtracting([10]) }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<1_500 {
        clock.advance(by: .milliseconds(10))
        output.receiveScreenSample(idle)
    }
    // Eight refinements at startup, then eight resent rounds of a key frame and two refinements each.
    #expect(sink.keyFrameTimestamps.count == 8)
    #expect(sink.timestamps.count == 1 + 8 + 8 * 3)
}

// Resent rounds repeat while the loss lasts, so coarser frames do not lengthen them past three.
@Test @MainActor func screenCaptureResendsAtMostThreeFramesARoundEvenWhenTheyComeOutCoarser() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.confirmsDelivery.withLock { $0 = true }
    sink.encodedQPs.withLock { $0 = Array(30...51) }
    // Every startup frame comes out coarser, so startup ends after sixteen refinements (frame 17), whose receipt
    // is lost like all later ones.
    sink.lostReceipts.withLock { $0 = Set(17...200) }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<1_500 {
        clock.advance(by: .milliseconds(10))
        output.receiveScreenSample(idle)
    }
    #expect(sink.keyFrameTimestamps.count == 8)
    #expect(sink.timestamps.count == 1 + 16 + 8 * 3)
}

@Test @MainActor func screenCaptureResendsOnlyTheKeyFrameForAMissingReceiptOnceTheQPIsClear() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.confirmsDelivery.withLock { $0 = true }
    sink.encodedQPs.withLock { $0 = [20] }
    // The only startup refinement's receipt is lost.
    sink.lostReceipts.withLock { $0 = [2] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<500 {
        clock.advance(by: .milliseconds(10))
        output.receiveScreenSample(idle)
    }
    #expect(sink.keyFrameTimestamps == [1_000_000_000 + 90_000_000 + 750_000_000])
    #expect(sink.timestamps.count == 1 + 1 + 1)
}

// The startup image is clear after one refinement, (30 + 20) / 2, but that refinement's receipt is lost. The resent
// key frame starts over at 34, and its round of three frames ends at (32 + 30) / 2 = 31, still not clear. The round's
// receipt shows the link works again, so the host refines on without another key frame: either until
// (28 + 27) / 2 = 27.5, or, while the QP stays at 34, up to eight frames from the key frame, as after ICE recovery.
// The round's coarser 35 and 36 do not count toward those eight, so the third case refines on to (28 + 26) / 2.
// When every frame after the key frame is coarser than the last, refinement still stops at sixteen frames.
@Test(arguments: [([30, 20, 34, 32, 30, 29, 28, 27], 6), ([30, 20, 34], 8),
                  ([30, 20, 34, 35, 36, 33, 31, 30, 29, 28, 26], 9), ([30, 20] + Array(34...51), 16)])
@MainActor func screenCaptureKeepsRefiningAResentRoundOnceItsReceiptArrivesWhileTheQPIsHigh(
    qps: [Int], resentFrames: Int
) throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.confirmsDelivery.withLock { $0 = true }
    sink.encodedQPs.withLock { $0 = qps }
    sink.lostReceipts.withLock { $0 = [2] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<500 {
        clock.advance(by: .milliseconds(10))
        output.receiveScreenSample(idle)
    }
    let resentAt: Int64 = 1_000_000_000 + 90_000_000 + 750_000_000
    #expect(sink.keyFrameTimestamps == [resentAt])
    let resent = (0..<Int64(resentFrames)).map { resentAt + $0 * 90_000_000 }
    #expect(sink.timestamps == [1_000_000_000, 1_090_000_000] + resent)
    #expect(sink.encodedPixels == Array(repeating: 42, count: 2 + resentFrames))

    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 2 + resentFrames)
}

@Test @MainActor func screenCaptureStillResendsAtMostEightRoundsWhenOnlyTheLastRefinementOfEachRoundIsLost() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.confirmsDelivery.withLock { $0 = true }
    sink.encodedQPs.withLock { $0 = [34] }
    // The QP stays high, so startup ends after eight refinements (frame 9) and each resent round, once its first
    // three frames are delivered, after eight frames from its key frame (frames 10–17, 18–25, …). The receipt
    // of each last refinement is lost.
    sink.lostReceipts.withLock { $0 = Set(stride(from: 9, through: 100, by: 8)) }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<3_000 {
        clock.advance(by: .milliseconds(10))
        output.receiveScreenSample(idle)
    }
    #expect(sink.keyFrameTimestamps.count == 8)
    #expect(sink.timestamps.count == 1 + 8 + 8 * 8)
}

@Test @MainActor func screenCaptureIgnoresReceiptsHeldUpByAnICEInterruptionWhenTimingResends() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink(clock: clock)
    sink.confirmsDelivery.withLock { $0 = true }
    // The startup refinements' receipts are stuck behind the interruption and arrive about 2 s late.
    sink.receiptDelay.withLock { $0 = .seconds(2) }
    // After a later change, the last refinement's receipt is lost.
    sink.lostReceipts.withLock { $0 = [13] }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    func run(for duration: Duration) {
        for _ in 0..<Int(duration / .milliseconds(10)) {
            clock.advance(by: .milliseconds(10))
            sink.deliverDueReceipts()
            output.receiveScreenSample(idle)
        }
    }
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    run(for: .milliseconds(500))
    #expect(sink.timestamps.count == 1 + 5)

    sink.receiptDelay.withLock { $0 = .milliseconds(50) }
    output.refreshAfterInterruption()
    // The capture queue still writes the pending frame back after the key frame reaches the sink, so let it
    // finish before this thread sends samples.
    output.queue.sync {}
    run(for: .milliseconds(2_500))
    #expect(sink.timestamps.count == 1 + 5 + 3)

    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 31, timescale: 1), pixel: 43))
    run(for: .seconds(2))
    // The resend follows the last refinement after the 750 ms minimum, not the 3 s the late receipts suggest.
    #expect(sink.keyFrameTimestamps == [1_500_000_000, 31_270_000_000 + 750_000_000])
}

@Test @MainActor func screenCaptureRetriesTheLatestStaticFrameAfterTheEncoderRecovers() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))

    sink.encoderPaused.withLock { $0 = true }
    for _ in 0..<5 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    #expect(sink.timestamps.count == 6)
    #expect(sink.encodedPixels == [42])

    sink.encoderPaused.withLock { $0 = false }
    clock.advance(by: .milliseconds(999))
    output.receiveScreenSample(idle)
    #expect(sink.encodedPixels == [42])

    clock.advance(by: .milliseconds(1))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.last == 2_450_000_000)
    #expect(sink.encodedPixels == [42, 42])

    // The discarded refinements did not count, so all five are made up at the refinement interval.
    for _ in 0..<4 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.dropFirst(6) == [2_450_000_000, 2_540_000_000, 2_630_000_000, 2_720_000_000,
                                             2_810_000_000])
    #expect(sink.encodedPixels == [42, 42, 42, 42, 42, 42])
}

@Test @MainActor func screenCaptureRequestsAKeyFrameUsingTheLastStaticImageAfterInterruption() async throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    for _ in 0..<5 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }

    clock.advance(by: .seconds(30))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 6)
    #expect(sink.keyFrameTimestamps.isEmpty)

    output.refreshAfterInterruption()
    try await waitFor(timeout: .seconds(15)) { !sink.keyFrameTimestamps.isEmpty }
    #expect(sink.timestamps.count == 7)
    #expect(sink.keyFrameTimestamps == [31_450_000_000])
    #expect(sink.latestPixel == 42)
    #expect(sink.refinementAges.last == .milliseconds(30_450))
}

@Test @MainActor func screenCaptureRecoversUsingTheNewImageIfTheOldOneCouldNotBeSent() async throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    sink.acceptsFrames.withLock { $0 = false }
    output.refreshAfterInterruption()
    try await waitFor(timeout: .seconds(15)) { sink.rejectedFrames.withLock { $0 } == 1 }

    sink.acceptsFrames.withLock { $0 = true }
    clock.advance(by: .seconds(1))
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 2, timescale: 1), pixel: 43))
    #expect(sink.latestPixel == 43)
    #expect(sink.keyFrameTimestamps == [2_000_000_000])
    #expect(sink.refinementAges.last == .zero)
}

@Test @MainActor func screenCaptureKeepsTheLastValidImageWhenAnInvalidCaptureArrives() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))
    output.receiveScreenSample(try screenSample(.complete, at: .invalid, pixel: 99))
    clock.advance(by: .milliseconds(120))
    output.receiveScreenSample(try screenSample(.idle, at: .invalid))
    #expect(sink.encodedPixels == [42, 42])
}

@Test(arguments: [SCFrameStatus.complete, .started])
@MainActor func screenCaptureRefreshesTheFirstFrameWhenTheDisplayWasAlreadyStaticAtConnection(
    status: SCFrameStatus
) throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    sink.acceptsFrames.withLock { $0 = false }
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(status, at: CMTime(value: 1, timescale: 1), pixel: 42))
    clock.advance(by: .seconds(2))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.isEmpty)

    sink.acceptsFrames.withLock { $0 = true }
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [3_000_000_000])
    #expect(sink.encodedPixels == [42])
    clock.advance(by: .milliseconds(89))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [3_000_000_000])
    clock.advance(by: .milliseconds(1))
    output.receiveScreenSample(idle)
    for _ in 0..<4 {
        clock.advance(by: .milliseconds(90))
        output.receiveScreenSample(idle)
    }
    clock.advance(by: .seconds(2))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [3_000_000_000, 3_090_000_000, 3_180_000_000, 3_270_000_000,
                                3_360_000_000, 3_450_000_000])
    #expect(sink.encodedPixels == [42, 42, 42, 42, 42, 42])
}

@Test(arguments: [SCFrameStatus.blank, .suspended])
@MainActor func screenCaptureDiscardsThePendingRefreshWhenTheDisplayStopsUpdating(status: SCFrameStatus) throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)

    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1)))
    output.receiveScreenSample(try screenSample(status, at: .invalid))
    clock.advance(by: .seconds(1))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000])

    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 2, timescale: 1)))
    clock.advance(by: .seconds(1))
    output.receiveScreenSample(idle)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 3, timescale: 1)))
    #expect(sink.timestamps.dropLast() == [1_000_000_000, 2_000_000_000, 3_000_000_000])
    let nextFrame = try #require(sink.timestamps.last)
    #expect(nextFrame > 3_000_000_000)
}

final class CaptureClock: Sendable {
    private let time = Mutex(ContinuousClock.now)
    func now() -> ContinuousClock.Instant { time.withLock { $0 } }
    func advance(by duration: Duration) { time.withLock { $0 += duration } }
}

func screenSample(
    _ status: SCFrameStatus, at timestamp: CMTime, pixel: UInt8 = 0, image: CVPixelBuffer? = nil
) throws -> CMSampleBuffer {
    let image = try image ?? testPixel(pixel)
    var format: CMVideoFormatDescription?
    try #require(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                             formatDescriptionOut: &format) == noErr)
    let description = try #require(format)
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: timestamp, decodeTimeStamp: .invalid)
    var sampleBuffer: CMSampleBuffer?
    try #require(CMSampleBufferCreateReadyWithImageBuffer(
        allocator: nil, imageBuffer: image, formatDescription: description, sampleTiming: &timing,
        sampleBufferOut: &sampleBuffer
    ) == noErr)
    let sample = try #require(sampleBuffer)
    let entries = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
    let attachment = unsafeBitCast(CFArrayGetValueAtIndex(entries, 0), to: CFMutableDictionary.self)
    let key = SCStreamFrameInfo.status.rawValue as NSString
    let value = NSNumber(value: status.rawValue)
    withExtendedLifetime((key, value)) {
        CFDictionarySetValue(attachment, Unmanaged.passUnretained(key).toOpaque(),
                             Unmanaged.passUnretained(value).toOpaque())
    }
    return sample
}

private func testPixel(_ pixel: UInt8) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess)
    let image = try #require(pixelBuffer)
    try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
    CVPixelBufferGetBaseAddress(image)?.storeBytes(of: pixel, as: UInt8.self)
    CVPixelBufferUnlockBaseAddress(image, [])
    return image
}

private final class RecordingVideoSink: SharedDisplayVideoSink {
    private let clock: CaptureClock?
    let acceptsFrames = Mutex(true)
    let encoderPaused = Mutex(false)
    let rejectedFrames = Mutex(0)
    let confirmsDelivery = Mutex(false)
    var confirmsRefinementDelivery: Bool { confirmsDelivery.withLock { $0 } }
    // 1-based indexes of accepted frames. WebRTC drops a frame still queued for a busy encoder without encoding it.
    let encoderQueueDrops = Mutex<Set<Int>>([])
    // Frames whose encoding finishes only when the test calls finishEncoding(_:).
    let slowEncodes = Mutex<Set<Int>>([])
    // QPs the encoder reports, in encoding order; the last one repeats. None means the QP is unknown.
    let encodedQPs = Mutex<[Int]>([])
    // How long after encoding the controller's receipt arrives; deliverDueReceipts() delivers it on the test clock.
    let receiptDelay = Mutex<Duration?>(nil)
    // 1-based indexes of accepted frames whose receipt never arrives.
    let lostReceipts = Mutex<Set<Int>>([])
    private let heldReceipts = Mutex<[(due: ContinuousClock.Instant, onDelivered: @Sendable () -> Void)]>([])
    private let unfinished = Mutex<[Int: (pixel: UInt8?, options: SharedDisplayFrameOptions)]>([:])
    private let received = Mutex<[(timestamp: Int64, pixel: UInt8?, keyFrame: Bool, refinementAge: Duration)]>([])
    private let encoded = Mutex<[UInt8?]>([])
    var timestamps: [Int64] { received.withLock { $0.map(\.timestamp) } }
    var keyFrameTimestamps: [Int64] { received.withLock { $0.filter(\.keyFrame).map(\.timestamp) } }
    var refinementAges: [Duration] { received.withLock { $0.map(\.refinementAge) } }
    var latestPixel: UInt8? { received.withLock { $0.last?.pixel } }
    var encodedPixels: [UInt8?] { encoded.withLock { $0 } }

    init(clock: CaptureClock? = nil) { self.clock = clock }

    func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions
    ) -> Bool {
        guard acceptsFrames.withLock({ $0 }) else {
            rejectedFrames.withLock { $0 += 1 }
            return false
        }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        let pixel = CVPixelBufferGetBaseAddress(buffer)?.load(as: UInt8.self)
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        let index = received.withLock {
            $0.append((timestampNanoseconds, pixel, options.forceKeyFrame, options.refinementAge))
            return $0.count
        }
        if encoderPaused.withLock({ $0 }) || encoderQueueDrops.withLock({ $0.contains(index) }) { return true }
        if slowEncodes.withLock({ $0.contains(index) }) {
            unfinished.withLock { $0[index] = (pixel, options) }
        } else {
            encode(index, pixel: pixel, options: options)
        }
        return true
    }

    func finishEncoding(_ index: Int) {
        guard let frame = unfinished.withLock({ $0.removeValue(forKey: index) }) else { return }
        encode(index, pixel: frame.pixel, options: frame.options)
    }

    private func encode(_ index: Int, pixel: UInt8?, options: SharedDisplayFrameOptions) {
        let count = encoded.withLock {
            $0.append(pixel)
            return $0.count
        }
        let qp = encodedQPs.withLock { $0.isEmpty ? nil : $0[min(count, $0.count) - 1] }
        options.onEncoded?(qp)
        guard confirmsRefinementDelivery, let onDelivered = options.onDelivered,
              !lostReceipts.withLock({ $0.contains(index) }) else { return }
        if let delay = receiptDelay.withLock({ $0 }), let clock {
            heldReceipts.withLock { $0.append((clock.now() + delay, onDelivered)) }
        } else {
            onDelivered()
        }
    }

    func deliverDueReceipts() {
        guard let now = clock?.now() else { return }
        let due = heldReceipts.withLock { held in
            let due = held.filter { $0.due <= now }
            held.removeAll { $0.due <= now }
            return due
        }
        for receipt in due { receipt.onDelivered() }
    }
}

@Test @MainActor func captureUsesSRGBWithTheBT709MatrixWhateverTheDisplay() {
    let configuration = ScreenCaptureKitDisplay.streamConfiguration(size: CGSize(width: 1920, height: 1080),
                                                                    framesPerSecond: 60)
    #expect(configuration.width == 1920 && configuration.height == 1080)
    #expect(configuration.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    #expect(configuration.colorSpaceName == CGColorSpace.sRGB)
    #expect(configuration.colorMatrix == CGDisplayStream.yCbCrMatrix_ITU_R_709_2)
    #expect(!configuration.showsCursor)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func captureRetriesARejectedFrameRateChange(paused: Bool) async {
    struct ConfigurationRejected: Error {}

    var appliedPause = !paused
    var requests: [Bool] = []
    await ScreenCaptureKitDisplay.reconcileFrameRate(configuredPause: appliedPause, desiredPause: { paused }) { request in
        requests.append(request)
        if requests.count == 1 { throw ConfigurationRejected() }
        appliedPause = request
    }

    #expect(requests == [paused, paused])
    #expect(appliedPause == paused)
}
