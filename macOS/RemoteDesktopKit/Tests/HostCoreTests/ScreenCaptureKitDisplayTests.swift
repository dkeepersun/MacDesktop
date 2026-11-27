import CoreMedia
import CoreVideo
import Foundation
@testable import HostCore
import RemoteCore
import ScreenCaptureKit
import Synchronization
import Testing

@Test @MainActor func screenCaptureCountsTheFirstFrameOfEachStream() throws {
    let capture = ScreenCaptureKitDisplay()
    let sink = RecordingVideoSink()
    let output = capture.makeStreamOutput(sendingTo: sink)

    output.receiveScreenSample(try screenSample(.started, at: CMTime(value: 1, timescale: 1)))
    #expect(capture.frameCounts.delivered == 1)
    #expect(sink.timestamps.isEmpty)

    output.receiveScreenSample(try screenSample(.idle, at: .invalid))
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 2, timescale: 1)))
    output.receiveScreenSample(try screenSample(.started, at: .invalid))
    #expect(capture.frameCounts.delivered == 2)
    #expect(capture.frameCounts.idle == 1)
    #expect(sink.timestamps == [2_000_000_000])

    let restarted = capture.makeStreamOutput(sendingTo: sink)
    restarted.receiveScreenSample(try screenSample(.started, at: .zero))
    #expect(capture.frameCounts.delivered == 3)
    #expect(capture.frameCounts.idle == 1)
    #expect(sink.timestamps == [2_000_000_000])
}

private func screenSample(_ status: SCFrameStatus, at timestamp: CMTime) throws -> CMSampleBuffer {
    var pixelBuffer: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess)
    let image = try #require(pixelBuffer)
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

private final class RecordingVideoSink: SharedDisplayVideoSink {
    private let received = Mutex<[Int64]>([])
    var timestamps: [Int64] { received.withLock { $0 } }

    func capture(_ buffer: CVPixelBuffer, timestampNanoseconds: Int64) {
        received.withLock { $0.append(timestampNanoseconds) }
    }
}
