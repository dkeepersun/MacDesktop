import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import RemoteCore
import ScreenCaptureKit

@MainActor public final class ScreenCaptureKitDisplay: DisplayCapture {
    private var capture: (stream: SCStream, output: DisplayStreamOutput)?

    public private(set) var displayBounds: CGRect?

    public init() {}

    public func start(sendingTo sink: any SharedDisplayVideoSink) async throws {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        else { throw CaptureError.permissionRequired }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
        else { throw CaptureError.mainDisplayUnavailable }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let width = filter.contentRect.width * CGFloat(filter.pointPixelScale)
        let height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
        guard width >= 2, height >= 2 else { throw CaptureError.mainDisplayUnavailable }

        let scale = min(1, 1920 / width, 1080 / height)
        let configuration = SCStreamConfiguration()
        // NV12 uses 2×2 chroma blocks. Round each dimension down to the nearest even pixel.
        configuration.width = max(2, Int(width * scale / 2) * 2)
        configuration.height = max(2, Int(height * scale / 2) * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.showsCursor = false

        let output = DisplayStreamOutput(sink: sink)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        try await stream.startCapture()
        displayBounds = CGDisplayBounds(display.displayID)
        capture = (stream, output)
    }

    public func stop() async {
        guard let capture else { return }
        try? await capture.stream.stopCapture()
        displayBounds = nil
        self.capture = nil
    }

    private enum CaptureError: Error {
        case permissionRequired
        case mainDisplayUnavailable
    }
}

private final class DisplayStreamOutput: NSObject, SCStreamOutput {
    let queue = DispatchQueue(label: "com.dkeepersun.macdesktop.display-capture")
    private let sink: any SharedDisplayVideoSink

    init(sink: any SharedDisplayVideoSink) {
        self.sink = sink
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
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
