import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import OSLog
import RemoteCore
import ScreenCaptureKit
import Synchronization

@MainActor public final class ScreenCaptureKitDisplay: NSObject, DisplayCapture {
    private struct Capture {
        let stream: SCStream
        let output: DisplayStreamOutput
        let size: CGSize
        let framesPerSecond: Int32
    }

    private var capture: Capture?
    private var frameRatePaused = false
    private var frameRateUpdate: Task<Void, Never>?
    private static let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "capture")
    public private(set) var displayBounds: CGRect?
    private let counts = DisplayFrameCounter()
    public var frameCounts: CaptureFrameCounts { counts.snapshot }

    public var mainDisplay: SharedDisplayConfiguration? {
        let id = CGMainDisplayID()
        guard CGDisplayIsOnline(id) != 0, let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        return SharedDisplayConfiguration(
            id: id, logicalSize: CGDisplayBounds(id).size,
            pixelSize: CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
        )
    }

    public var onDisplayConfigurationChange: (@MainActor () -> Void)? {
        didSet {
            let name = NSApplication.didChangeScreenParametersNotification
            if onDisplayConfigurationChange == nil {
                NotificationCenter.default.removeObserver(self, name: name, object: nil)
            } else if oldValue == nil {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(displayConfigurationDidChange(_:)), name: name, object: nil
                )
            }
        }
    }

    public var onCaptureStopped: (@MainActor (any Error) -> Void)?
    // One delegate serves every stream; only a stop of the current capture stream is reported.
    private lazy var streamStops = StreamStopObserver { [weak self] stream, error in
        Task { @MainActor in self?.streamDidStop(stream, error: error) }
    }

    public override init() { super.init() }

    private func streamDidStop(_ stopped: StreamStopObserver.StoppedStream, error: any Error) {
        // A stream this adapter already stopped or replaced is not the current capture any more.
        guard let capture, capture.stream === stopped.stream else { return }
        onCaptureStopped?(error)
    }

    @objc private func displayConfigurationDidChange(_ notification: Notification) {
        onDisplayConfigurationChange?()
    }

    public func start(
        displayID: CGDirectDisplayID, configuration video: SharedDisplayVideoConfiguration,
        frameRatePaused initiallyPaused: Bool, sendingTo sink: any SharedDisplayVideoSink
    ) async throws {
        frameRatePaused = initiallyPaused
        var configuredPause = initiallyPaused
        let output = makeStreamOutput(sendingTo: sink)
        let (stream, bounds, size) = try await startStream(displayID: displayID, output: output) { filter in
            let width = filter.contentRect.width * CGFloat(filter.pointPixelScale)
            let height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
            guard let size = video.captureSize(for: CGSize(width: width, height: height))
            else { throw DisplayCaptureError.mainDisplayUnavailable }

            configuredPause = frameRatePaused
            return Self.streamConfiguration(size: size, framesPerSecond: configuredPause ? 1 : video.framesPerSecond)
        }
        capture = Capture(stream: stream, output: output, size: size, framesPerSecond: video.framesPerSecond)
        displayBounds = bounds
        updateFrameRate(from: configuredPause)
    }

    /// The capture format. Colours are fixed to sRGB with the BT.709 matrix instead of following the host's
    /// display (often Display P3): the stream's VUI says so and the controller draws into an sRGB layer
    /// (docs/video-color-pipeline.md). Wide-gamut colours are clipped to sRGB, which suits a remote desktop.
    static func streamConfiguration(size: CGSize, framesPerSecond: Int32) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: framesPerSecond)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.showsCursor = false
        return configuration
    }

    func makeStreamOutput(
        sendingTo sink: any SharedDisplayVideoSink,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) -> DisplayStreamOutput {
        DisplayStreamOutput(sink: sink, counts: counts, now: now)
    }

    public func checkScreenRecording() async throws {
        let output = DisplayStreamOutput(sink: nil)
        let (stream, _, _) = try await startStream(output: output) { _ in
            let configuration = SCStreamConfiguration()
            configuration.width = 64
            configuration.height = 64
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            return configuration
        }
        try? await stream.stopCapture()
    }

    /// The main display for the controllers' host cards (DKS-515): one screenshot about 320 pixels wide, as a JPEG
    /// of at most 30 KB. It starts no stream, so the session's capture and the permission probe are left alone.
    public static func captureThumbnail() async throws -> HostThumbnailImage {
        guard CGPreflightScreenCaptureAccess() else { throw DisplayCaptureError.screenRecordingDenied }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
        else { throw DisplayCaptureError.mainDisplayUnavailable }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let size = HostThumbnailEncoder.size(for: filter.contentRect.size)
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard let jpeg = HostThumbnailEncoder.jpeg(image) else { throw DisplayCaptureError.mainDisplayUnavailable }
        return HostThumbnailImage(jpeg: jpeg, width: image.width, height: image.height)
    }

    private func startStream(
        displayID: CGDirectDisplayID? = nil, output: DisplayStreamOutput,
        configure: (SCContentFilter) throws -> SCStreamConfiguration
    ) async throws -> (SCStream, CGRect, CGSize) {
        guard CGPreflightScreenCaptureAccess() else { throw DisplayCaptureError.screenRecordingDenied }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            let targetID = displayID ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == targetID })
            else { throw DisplayCaptureError.mainDisplayUnavailable }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let bounds = CGDisplayBounds(display.displayID)
            let configuration = try configure(filter)
            let size = CGSize(width: configuration.width, height: configuration.height)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: streamStops)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
            return (stream, bounds, size)
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw DisplayCaptureError.screenRecordingDenied
        }
    }

    public func stop() async {
        guard let capture else { return }
        self.capture = nil
        frameRateUpdate?.cancel()
        await frameRateUpdate?.value
        try? await capture.stream.stopCapture()
        displayBounds = nil
    }

    public func setFrameRatePaused(_ paused: Bool) {
        let previousPause = frameRatePaused
        frameRatePaused = paused
        updateFrameRate(from: previousPause)
    }

    private func updateFrameRate(from previousPause: Bool) {
        guard let capture, previousPause != frameRatePaused, frameRateUpdate == nil else { return }
        // Apply updates serially. If the request changes during an update, apply the latest rate next.
        frameRateUpdate = Task { [weak self] in
            defer { self?.frameRateUpdate = nil }
            await ScreenCaptureKitDisplay.reconcileFrameRate(
                configuredPause: previousPause,
                desiredPause: { [weak self] in
                    guard let self, self.capture?.stream === capture.stream else { return nil }
                    return self.frameRatePaused
                },
                updateConfiguration: { paused in
                    let framesPerSecond = paused ? 1 : capture.framesPerSecond
                    try await capture.stream.updateConfiguration(
                        Self.streamConfiguration(size: capture.size, framesPerSecond: framesPerSecond)
                    )
                }
            )
        }
    }

    static func reconcileFrameRate(
        configuredPause: Bool, desiredPause: () -> Bool?, updateConfiguration: (Bool) async throws -> Void
    ) async {
        let firstRetry = Duration.milliseconds(100)
        var retryDelay = firstRetry
        var appliedPause = configuredPause
        while !Task.isCancelled, let paused = desiredPause(), appliedPause != paused {
            do {
                try await updateConfiguration(paused)
                appliedPause = paused
                retryDelay = firstRetry
            } catch {
                guard desiredPause() == paused else { continue }
                if retryDelay == firstRetry {
                    logger.error("Could not set capture paused=\(paused): \(String(describing: error), privacy: .public)")
                }
                do { try await Task.sleep(for: retryDelay) }
                catch { return }
                retryDelay = min(retryDelay * 2, .seconds(2))
            }
        }
    }

    public func refreshStaticFrame() {
        capture?.output.refreshAfterInterruption()
    }
}

private final class DisplayFrameCounter: Sendable {
    private let counts = Mutex(CaptureFrameCounts())
    var snapshot: CaptureFrameCounts { counts.withLock { $0 } }

    func recordIdleFrame() { counts.withLock { $0.idle += 1 } }
    func recordDeliveredFrame() { counts.withLock { $0.delivered += 1 } }
}

// The stream callbacks and requests from the session engine run on queue.
final class DisplayStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private static let refinementInterval = Duration.milliseconds(90)
    // About 7 s at the minimum receipt timeout, 25 s at the maximum: a longer loss makes ICE report a
    // disconnection, and its recovery starts a new refresh.
    private static let deliveryRetryLimit = 8

    // Refinements stop once the encoded QP is clear, at the latest after `maximum` that were not coarser, or
    // `ceiling` in all. Without a QP from the encoder they stop after `fixedCount`, which is also how many unencoded submissions in a row mean WebRTC
    // suspended the encoder.
    private struct Refinements: Equatable {
        static let startup = Refinements(fixedCount: 5, maximum: 8, ceiling: 16)
        // After a change following idle, and after ICE recovers.
        static let refresh = Refinements(fixedCount: 3, maximum: 8, ceiling: 16)
        // Rounds resent for a missing receipt repeat while the loss lasts, so they keep the short burst. Once all
        // of a round's frames are encoded and the newest is delivered, the link works again: the round goes on as a
        // refresh, refining an image still not clear without another key frame. Coarser frames do not lengthen
        // these rounds: their ceiling is their maximum.
        static let resend = Refinements(fixedCount: 3, maximum: 3, ceiling: 3)
        let fixedCount: Int
        let maximum: Int
        // A refinement that comes out coarser than the frame before it got no encoder budget and refined nothing
        // (under load, the refinements queued behind a slow key frame, while WebRTC briefly lowers the target), so
        // it does not count toward `maximum`. `ceiling` bounds all of them.
        let ceiling: Int

        // At least one refinement, whose receipt confirms delivery.
        func isFinished(_ encoded: RefreshCompletion.Encoded) -> Bool {
            switch encoded.clear {
            case true?: encoded.count >= 1
            case false?: encoded.count - encoded.coarser >= maximum || encoded.count >= ceiling
            case nil: encoded.count >= fixedCount
            }
        }
    }

    // How long a refinement takes from submission to its decode receipt, smoothed like TCP's retransmission
    // timer (RFC 6298). Late receipts of abandoned rounds still count, so a long round trip lengthens the
    // timeout instead of using up the resends.
    // A receipt held up by an ICE interruption measures the outage, not the round trip, so it is ignored.
    private final class ReceiptRoundTrip: Sendable {
        private static let minimumTimeout = Duration.milliseconds(750)
        private static let maximumTimeout = Duration.seconds(3)
        private struct State {
            var estimate: (smoothed: Duration, variation: Duration)?
            var interruptions = 0
        }
        private let state = Mutex(State())

        var interruptions: Int { state.withLock { $0.interruptions } }
        func interrupted() { state.withLock { $0.interruptions += 1 } }

        func record(_ sample: Duration, sentAfter interruptions: Int) {
            state.withLock { state in
                guard state.interruptions == interruptions else { return }
                guard let (smoothed, variation) = state.estimate else {
                    state.estimate = (sample, sample / 2)
                    return
                }
                let deviation = sample > smoothed ? sample - smoothed : smoothed - sample
                state.estimate = (smoothed * 7 / 8 + sample / 8, variation * 3 / 4 + deviation / 4)
            }
        }

        var timeout: Duration {
            let estimated = state.withLock { $0.estimate.map { $0.smoothed + $0.variation * 4 } } ?? .zero
            return min(Self.maximumTimeout, max(Self.minimumTimeout, estimated))
        }
    }

    // QPs of the frames encoded from one image, in encoding order. A resend starts over from its key frame.
    // record(_:) and RefreshCompletion.encoded(_:_:) take separate locks, so a verdict belongs to the frame
    // whose onEncoded stored it only because the encoder calls onEncoded serially, in encoding order, as
    // WebRTC's H.264 encoder callback does.
    private final class EncodedQuality: Sendable {
        struct Verdict {
            // Like the controller, whether the image is clear so far; nil when the encoder reported no QP.
            let clear: Bool?
            // Whether the frame came out coarser than the one before it.
            let coarser: Bool
        }
        private let latest = Mutex<(previous: Int?, newest: Int?)>((nil, nil))

        func record(_ qp: Int?) -> Verdict {
            latest.withLock { latest in
                latest = (latest.newest, qp)
                let clear = qp.map { qp in
                    SharedDisplayClarity.isClear(averageQP: SharedDisplayClarity.averageQP(previous: latest.previous,
                                                                                          newest: qp))
                }
                let coarser = qp.flatMap { qp in latest.previous.map { qp > $0 } } ?? false
                return Verdict(clear: clear, coarser: coarser)
            }
        }
    }

    // Requested after an interruption, until the encoder produces it.
    private final class KeyFrameRequest: Sendable {
        let encoded = Mutex(false)
    }

    // WebRTC can drop a submitted frame from its encoder queue (DroppedFrames.EncoderQueue) without encoding it,
    // so refinements count only once the encoder reports them.
    private final class RefreshCompletion: Sendable {
        struct Encoded {
            var count = 0
            var coarser = 0
            var clear: Bool?
        }
        private struct Submissions {
            var sent = 0
            var encoded = Encoded()
            var newestEncoded = 0
            var delivered = 0
        }
        private let submissions = Mutex(Submissions())
        // Read together, so the counts never pair with the QP verdict of an earlier frame.
        var encodedRefinements: Encoded { submissions.withLock { $0.encoded } }
        // Each refinement is finer than the last, so only a receipt for the newest encoded one ends the retries.
        var newestIsDelivered: Bool { submissions.withLock { $0.delivered >= $0.newestEncoded } }
        // Submissions after the newest encoded one, still in the encoder or dropped by it.
        var unencodedSubmissions: Int { submissions.withLock { $0.sent - $0.newestEncoded } }
        var nextSubmission: Int { submissions.withLock { $0.sent + 1 } }
        func sent(_ submission: Int, awaitingReceipt: Bool) {
            submissions.withLock {
                $0.sent = submission
                // Before the receipt channel opens, the encoder attaches no receipt ID, so none will come back.
                if !awaitingReceipt { $0.delivered = max($0.delivered, submission) }
            }
        }
        func encoded(_ submission: Int, _ verdict: EncodedQuality.Verdict) {
            submissions.withLock {
                $0.encoded.count += 1
                if verdict.coarser { $0.encoded.coarser += 1 }
                $0.encoded.clear = verdict.clear
                $0.newestEncoded = max($0.newestEncoded, submission)
            }
        }
        func delivered(_ submission: Int) { submissions.withLock { $0.delivered = max($0.delivered, submission) } }
    }

    private struct PendingFrame {
        let buffer: CVPixelBuffer
        let capturedAt: ContinuousClock.Instant
        var lastSubmission: ContinuousClock.Instant
        var submitted: Bool
        var refinements: Refinements
        var quality: EncodedQuality
        var refresh: RefreshCompletion?
        var deliveryRetries = 0
    }

    let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.display-capture")
    private let sink: (any SharedDisplayVideoSink)?
    private let counts: DisplayFrameCounter?
    private let now: @Sendable () -> ContinuousClock.Instant
    // Pending pixels and timestamps stay on the serial capture queue.
    private var pendingFrame: PendingFrame?
    private var recovery: KeyFrameRequest?
    private var lastTimestamp: Int64?
    private var hasSubmittedFrame = false
    private let receiptRoundTrip = ReceiptRoundTrip()

    fileprivate init(
        sink: (any SharedDisplayVideoSink)?, counts: DisplayFrameCounter? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.sink = sink
        self.counts = counts
        self.now = now
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        receiveScreenSample(sample)
    }

    func refreshAfterInterruption() {
        queue.async { [weak self] in
            guard let self, let sink else { return }
            recovery = KeyFrameRequest()
            receiptRoundTrip.interrupted()
            pendingFrame?.deliveryRetries = 0
            pendingFrame?.refinements = .refresh
            pendingFrame?.quality = EncodedQuality()
            pendingFrame?.refresh = nil
            refreshIfIdle(sendingTo: sink, immediately: true)
        }
    }

    private var pendingRecovery: KeyFrameRequest? {
        if recovery?.encoded.withLock({ $0 }) == true { recovery = nil }
        return recovery
    }

    func receiveScreenSample(_ sample: CMSampleBuffer) {
        guard let sink, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int
        else { return }
        if status == SCFrameStatus.idle.rawValue {
            counts?.recordIdleFrame()
            refreshIfIdle(sendingTo: sink)
            return
        }
        guard status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue else {
            pendingFrame = nil
            return
        }
        guard let buffer = sample.imageBuffer, sample.presentationTimeStamp.isNumeric else { return }

        counts?.recordDeliveredFrame()
        let timestamp = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000_000, method: .default)
        // A sample queued before a refresh can arrive with an older presentation time.
        let nextTimestamp = max(timestamp.value, lastTimestamp.map { $0 + 1 } ?? timestamp.value)
        lastTimestamp = nextTimestamp
        let sampledAt = now()
        let recovery = pendingRecovery
        let quality = EncodedQuality()
        let submitted = sink.capture(buffer, timestampNanoseconds: nextTimestamp, options: .init(
            forceKeyFrame: recovery != nil,
            onEncoded: { qp in
                _ = quality.record(qp)
                recovery?.encoded.withLock { $0 = true }
            }
        ))
        let refinements: Refinements = hasSubmittedFrame ? .refresh : .startup
        if submitted { hasSubmittedFrame = true }
        pendingFrame = PendingFrame(buffer: buffer, capturedAt: sampledAt, lastSubmission: sampledAt,
                                    submitted: submitted, refinements: refinements, quality: quality)
    }

    private func refreshIfIdle(sendingTo sink: any SharedDisplayVideoSink, immediately: Bool = false) {
        guard var pendingFrame, let lastTimestamp else { return }
        let encoded = pendingFrame.refresh?.encodedRefinements ?? RefreshCompletion.Encoded()
        if pendingFrame.refinements == .resend, encoded.count >= Refinements.resend.maximum,
           pendingFrame.refresh?.newestIsDelivered == true {
            pendingFrame.refinements = .refresh
            self.pendingFrame = pendingFrame
        }
        let burstFinished = pendingFrame.refinements.isFinished(encoded)
        let retryDelivery = burstFinished && sink.confirmsRefinementDelivery
            && pendingFrame.refresh?.newestIsDelivered != true
        if burstFinished, !retryDelivery || pendingFrame.deliveryRetries >= Self.deliveryRetryLimit { return }

        let sampledAt = now()
        let idleTime = pendingFrame.lastSubmission.duration(to: sampledAt)
        if pendingFrame.submitted, !immediately {
            // Back off if WebRTC suspended the encoder and discards every refinement.
            let suspended = (pendingFrame.refresh?.unencodedSubmissions ?? 0) >= pendingFrame.refinements.fixedCount
            let interval: Duration = if retryDelivery {
                receiptRoundTrip.timeout
            } else if suspended {
                .seconds(1)
            } else {
                Self.refinementInterval
            }
            guard idleTime >= interval else { return }
        }
        if retryDelivery {
            // Resend a key frame and refine it again, as after an ICE interruption.
            recovery = KeyFrameRequest()
            pendingFrame.refinements = .resend
            pendingFrame.quality = EncodedQuality()
            pendingFrame.refresh = nil
            pendingFrame.deliveryRetries += 1
        }
        let elapsed = idleTime.components
        let nanoseconds = elapsed.seconds * 1_000_000_000 + elapsed.attoseconds / 1_000_000_000
        let timestamp = lastTimestamp + max(1, nanoseconds)
        // A frame captured before connection still needs its first submission before we request a refresh.
        let recovery = pendingRecovery
        if (pendingFrame.submitted || recovery != nil), pendingFrame.refresh == nil {
            pendingFrame.refresh = RefreshCompletion()
        }
        let submission = pendingFrame.refresh?.nextSubmission ?? 0
        let onEncoded = { @Sendable [refresh = pendingFrame.refresh, quality = pendingFrame.quality] (qp: Int?) in
            // Recorded even without a refresh, as for the first frame sent after connection: like the controller,
            // its QP is averaged with the next frame's. As an argument of refresh?.encoded it would be skipped.
            let verdict = quality.record(qp)
            refresh?.encoded(submission, verdict)
            recovery?.encoded.withLock { $0 = true }
        }
        let interruptions = receiptRoundTrip.interruptions
        let onDelivered = pendingFrame.refresh.map { [now, receiptRoundTrip] refresh in
            { @Sendable in
                refresh.delivered(submission)
                receiptRoundTrip.record(sampledAt.duration(to: now()), sentAfter: interruptions)
            }
        }
        let refinementAge = pendingFrame.capturedAt.duration(to: sampledAt)
        guard sink.capture(pendingFrame.buffer, timestampNanoseconds: timestamp, options: .init(
            refinementAge: refinementAge, forceKeyFrame: recovery != nil,
            onEncoded: onEncoded, onDelivered: onDelivered
        )) else { return }
        pendingFrame.refresh?.sent(submission, awaitingReceipt: sink.confirmsRefinementDelivery)
        self.lastTimestamp = timestamp
        pendingFrame.lastSubmission = sampledAt
        hasSubmittedFrame = true
        pendingFrame.submitted = true
        self.pendingFrame = pendingFrame
    }
}
