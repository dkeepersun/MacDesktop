import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import RemoteCore
import ScreenCaptureKit
import Synchronization

@MainActor public final class ScreenCaptureKitDisplay: NSObject, DisplayCapture {
    private var capture: (stream: SCStream, output: DisplayStreamOutput, bounds: CGRect)?
    public var displayBounds: CGRect? { capture?.bounds }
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
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws {
        let output = makeStreamOutput(sendingTo: sink)
        let (stream, bounds) = try await startStream(displayID: displayID, output: output) { filter in
            let width = filter.contentRect.width * CGFloat(filter.pointPixelScale)
            let height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
            guard let size = video.captureSize(for: CGSize(width: width, height: height))
            else { throw DisplayCaptureError.mainDisplayUnavailable }

            return Self.streamConfiguration(size: size, framesPerSecond: video.framesPerSecond)
        }
        capture = (stream, output, bounds)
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
        let (stream, _) = try await startStream(output: output) { _ in
            let configuration = SCStreamConfiguration()
            configuration.width = 64
            configuration.height = 64
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            return configuration
        }
        try? await stream.stopCapture()
    }

    private func startStream(
        displayID: CGDirectDisplayID? = nil, output: DisplayStreamOutput,
        configure: (SCContentFilter) throws -> SCStreamConfiguration
    ) async throws -> (SCStream, CGRect) {
        guard CGPreflightScreenCaptureAccess() else { throw DisplayCaptureError.screenRecordingDenied }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            let targetID = displayID ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == targetID })
            else { throw DisplayCaptureError.mainDisplayUnavailable }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let bounds = CGDisplayBounds(display.displayID)
            let stream = SCStream(filter: filter, configuration: try configure(filter), delegate: streamStops)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
            return (stream, bounds)
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw DisplayCaptureError.screenRecordingDenied
        }
    }

    public func stop() async {
        guard let capture else { return }
        try? await capture.stream.stopCapture()
        self.capture = nil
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
    private static let deliveryRetryInterval = Duration.milliseconds(750)
    // About 7 s: a longer loss makes ICE report a disconnection, and its recovery starts a new refresh.
    private static let deliveryRetryLimit = 8
    private static let refinementCount = 3
    private static let startupRefinementCount = 5

    // Requested after an interruption, until the encoder produces it.
    private final class KeyFrameRequest: Sendable {
        let encoded = Mutex(false)
    }

    // WebRTC can drop a submitted frame from its encoder queue (DroppedFrames.EncoderQueue) without encoding it,
    // so refinements count only once the encoder reports them.
    private final class RefreshCompletion: Sendable {
        private struct Submissions {
            var sent = 0
            var encoded = 0
            var newestEncoded = 0
            var delivered = 0
        }
        private let submissions = Mutex(Submissions())
        var encodedCount: Int { submissions.withLock { $0.encoded } }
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
        func encoded(_ submission: Int) {
            submissions.withLock {
                $0.encoded += 1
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
        var refinementLimit: Int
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
            pendingFrame?.deliveryRetries = 0
            pendingFrame?.refinementLimit = Self.refinementCount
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
        let onEncoded = recovery.map { recovery in
            { @Sendable in recovery.encoded.withLock { $0 = true } }
        }
        let submitted = sink.capture(buffer, timestampNanoseconds: nextTimestamp,
                                     options: .init(forceKeyFrame: recovery != nil, onEncoded: onEncoded))
        let refinementLimit = hasSubmittedFrame ? Self.refinementCount : Self.startupRefinementCount
        if submitted { hasSubmittedFrame = true }
        pendingFrame = PendingFrame(buffer: buffer, capturedAt: sampledAt, lastSubmission: sampledAt,
                                    submitted: submitted, refinementLimit: refinementLimit)
    }

    private func refreshIfIdle(sendingTo sink: any SharedDisplayVideoSink, immediately: Bool = false) {
        guard var pendingFrame, let lastTimestamp else { return }
        let burstFinished = (pendingFrame.refresh?.encodedCount ?? 0) >= pendingFrame.refinementLimit
        let retryDelivery = burstFinished && sink.confirmsRefinementDelivery
            && pendingFrame.refresh?.newestIsDelivered != true
        if burstFinished, !retryDelivery || pendingFrame.deliveryRetries >= Self.deliveryRetryLimit { return }

        let sampledAt = now()
        let idleTime = pendingFrame.lastSubmission.duration(to: sampledAt)
        if pendingFrame.submitted, !immediately {
            // Back off if WebRTC suspended the encoder and discards every refinement.
            let suspended = (pendingFrame.refresh?.unencodedSubmissions ?? 0) >= pendingFrame.refinementLimit
            let interval: Duration = if retryDelivery {
                Self.deliveryRetryInterval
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
            pendingFrame.refinementLimit = Self.refinementCount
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
        let onEncoded = pendingFrame.refresh.map { refresh in
            { @Sendable in
                refresh.encoded(submission)
                recovery?.encoded.withLock { $0 = true }
            }
        }
        let onDelivered = pendingFrame.refresh.map { refresh in
            { @Sendable in refresh.delivered(submission) }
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
