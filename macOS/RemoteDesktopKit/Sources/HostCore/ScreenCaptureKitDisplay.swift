import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import RemoteCore
import ScreenCaptureKit

@MainActor public final class ScreenCaptureKitDisplay: NSObject, DisplayCapture {
    private var capture: (stream: SCStream, output: DisplayStreamOutput, bounds: CGRect)?
    public var displayBounds: CGRect? { capture?.bounds }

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

    public override init() { super.init() }

    @objc private func displayConfigurationDidChange(_ notification: Notification) {
        onDisplayConfigurationChange?()
    }

    public func start(displayID: CGDirectDisplayID, sendingTo sink: any SharedDisplayVideoSink) async throws {
        let output = DisplayStreamOutput(sink: sink)
        let (stream, bounds) = try await startStream(displayID: displayID, output: output) { filter in
            let width = filter.contentRect.width * CGFloat(filter.pointPixelScale)
            let height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
            guard width >= 2, height >= 2 else { throw DisplayCaptureError.mainDisplayUnavailable }

            let scale = min(1, 1920 / width, 1080 / height)
            let configuration = SCStreamConfiguration()
            // NV12 uses 2×2 chroma blocks. Round each dimension down to the nearest even pixel.
            configuration.width = max(2, Int(width * scale / 2) * 2)
            configuration.height = max(2, Int(height * scale / 2) * 2)
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.showsCursor = false
            return configuration
        }
        capture = (stream, output, bounds)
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
            let stream = SCStream(filter: filter, configuration: try configure(filter), delegate: nil)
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

private final class DisplayStreamOutput: NSObject, SCStreamOutput {
    let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.display-capture")
    private let sink: (any SharedDisplayVideoSink)?

    init(sink: (any SharedDisplayVideoSink)?) {
        self.sink = sink
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let sink, type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer,
              sample.presentationTimeStamp.isNumeric
        else { return }

        let timestamp = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000_000, method: .default)
        sink.capture(buffer, timestampNanoseconds: timestamp.value)
    }
}
