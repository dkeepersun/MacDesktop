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
    private var capture: (stream: SCStream, output: DisplayStreamOutput, bounds: CGRect, stops: StreamStopObserver)?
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

    public override init() { super.init() }

    @objc private func displayConfigurationDidChange(_ notification: Notification) {
        onDisplayConfigurationChange?()
    }

    public func start(
        displayID: CGDirectDisplayID, configuration video: SharedDisplayVideoConfiguration,
        sendingTo sink: any SharedDisplayVideoSink
    ) async throws {
        let output = makeStreamOutput(sendingTo: sink)
        let stops = StreamStopObserver { [weak self] stream, error in
            Task { @MainActor in self?.streamDidStop(stream, error: error) }
        }
        let (stream, bounds) = try await startStream(displayID: displayID, output: output, delegate: stops) { filter in
            let width = filter.contentRect.width * CGFloat(filter.pointPixelScale)
            let height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
            guard let size = video.captureSize(for: CGSize(width: width, height: height))
            else { throw DisplayCaptureError.mainDisplayUnavailable }

            let configuration = SCStreamConfiguration()
            configuration.width = Int(size.width)
            configuration.height = Int(size.height)
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: video.framesPerSecond)
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.showsCursor = false
            return configuration
        }
        capture = (stream, output, bounds, stops)
    }

    private func streamDidStop(_ stream: ObjectIdentifier, error: any Error) {
        guard let capture, ObjectIdentifier(capture.stream) == stream else { return }
        onCaptureStopped?(error)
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
        displayID: CGDirectDisplayID? = nil, output: DisplayStreamOutput, delegate: (any SCStreamDelegate)? = nil,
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
            let stream = SCStream(filter: filter, configuration: try configure(filter), delegate: delegate)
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
}

private final class DisplayFrameCounter: Sendable {
    private let counts = Mutex(CaptureFrameCounts())
    var snapshot: CaptureFrameCounts { counts.withLock { $0 } }

    func recordIdleFrame() { counts.withLock { $0.idle += 1 } }
    func recordDeliveredFrame() { counts.withLock { $0.delivered += 1 } }
}

final class DisplayStreamOutput: NSObject, SCStreamOutput {
    private final class RefreshCompletion: Sendable {
        let encoded = Mutex(false)
    }

    private struct PendingFrame {
        let buffer: CVPixelBuffer
        var sampledAt: ContinuousClock.Instant
        var submitted: Bool
        var refresh: RefreshCompletion?
    }

    let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.display-capture")
    private let sink: (any SharedDisplayVideoSink)?
    private let counts: DisplayFrameCounter?
    private let now: @Sendable () -> ContinuousClock.Instant
    // Pending pixels and timestamps stay on the serial capture queue.
    private var pendingFrame: PendingFrame?
    private var lastTimestamp: Int64?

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
        pendingFrame = nil
        guard status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.started.rawValue,
              let buffer = sample.imageBuffer, sample.presentationTimeStamp.isNumeric else { return }

        counts?.recordDeliveredFrame()
        let timestamp = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000_000, method: .default)
        // A sample queued before a refresh can arrive with an older presentation time.
        let nextTimestamp = max(timestamp.value, lastTimestamp.map { $0 + 1 } ?? timestamp.value)
        lastTimestamp = nextTimestamp
        let sampledAt = now()
        let submitted = sink.capture(buffer, timestampNanoseconds: nextTimestamp)
        pendingFrame = PendingFrame(buffer: buffer, sampledAt: sampledAt, submitted: submitted)
    }

    private func refreshIfIdle(sendingTo sink: any SharedDisplayVideoSink) {
        guard var pendingFrame, let lastTimestamp else { return }
        if pendingFrame.refresh?.encoded.withLock({ $0 }) == true {
            self.pendingFrame = nil
            return
        }
        let sampledAt = now()
        let idleTime = pendingFrame.sampledAt.duration(to: sampledAt)
        guard !pendingFrame.submitted || idleTime >= .seconds(1) else { return }
        let elapsed = idleTime.components
        let nanoseconds = elapsed.seconds * 1_000_000_000 + elapsed.attoseconds / 1_000_000_000
        let timestamp = lastTimestamp + max(1, nanoseconds)
        // A frame captured before connection still needs its first submission before we request a refresh.
        if pendingFrame.submitted, pendingFrame.refresh == nil {
            pendingFrame.refresh = RefreshCompletion()
            self.pendingFrame = pendingFrame
        }
        let onEncoded = pendingFrame.refresh.map { refresh in
            { @Sendable in refresh.encoded.withLock { $0 = true } }
        }
        guard sink.capture(pendingFrame.buffer, timestampNanoseconds: timestamp, onEncoded: onEncoded) else { return }
        self.lastTimestamp = timestamp
        pendingFrame.sampledAt = sampledAt
        pendingFrame.submitted = true
        self.pendingFrame = pendingFrame
    }
}
