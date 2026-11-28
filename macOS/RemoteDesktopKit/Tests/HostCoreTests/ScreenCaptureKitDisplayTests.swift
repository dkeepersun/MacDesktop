import CoreMedia
import CoreVideo
import Foundation
@testable import HostCore
import RemoteCore
import ScreenCaptureKit
import Synchronization
import Testing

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

@Test @MainActor func screenCaptureRefreshesLatestStaticFrameOnceWhenConnected() throws {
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
    clock.advance(by: .milliseconds(999))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_750_000_000])

    sink.acceptsFrames.withLock { $0 = false }
    clock.advance(by: .milliseconds(1))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_750_000_000])

    sink.acceptsFrames.withLock { $0 = true }
    output.receiveScreenSample(idle)
    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 1_750_000_000, 2_750_000_000])
    #expect(sink.latestPixel == 42)
    #expect(capture.frameCounts.delivered == 2)
}

@Test @MainActor func screenCaptureRetriesTheLatestStaticFrameAfterTheEncoderRecovers() throws {
    let clock = CaptureClock()
    let sink = RecordingVideoSink()
    let output = ScreenCaptureKitDisplay().makeStreamOutput(sendingTo: sink, now: clock.now)
    let idle = try screenSample(.idle, at: .invalid)
    output.receiveScreenSample(try screenSample(.complete, at: CMTime(value: 1, timescale: 1), pixel: 42))

    sink.encoderPaused.withLock { $0 = true }
    clock.advance(by: .seconds(1))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 2_000_000_000])
    #expect(sink.encodedPixels == [42])

    sink.encoderPaused.withLock { $0 = false }
    clock.advance(by: .milliseconds(999))
    output.receiveScreenSample(idle)
    #expect(sink.encodedPixels == [42])

    clock.advance(by: .milliseconds(1))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [1_000_000_000, 2_000_000_000, 3_000_000_000])
    #expect(sink.encodedPixels == [42, 42])

    clock.advance(by: .seconds(10))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps.count == 3)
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
    clock.advance(by: .milliseconds(999))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [3_000_000_000])
    clock.advance(by: .milliseconds(1))
    output.receiveScreenSample(idle)
    clock.advance(by: .seconds(2))
    output.receiveScreenSample(idle)
    #expect(sink.timestamps == [3_000_000_000, 4_000_000_000])
    #expect(sink.encodedPixels == [42, 42])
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

private final class CaptureClock: Sendable {
    private let time = Mutex(ContinuousClock.now)
    func now() -> ContinuousClock.Instant { time.withLock { $0 } }
    func advance(by duration: Duration) { time.withLock { $0 += duration } }
}

private func screenSample(_ status: SCFrameStatus, at timestamp: CMTime, pixel: UInt8 = 0) throws -> CMSampleBuffer {
    var pixelBuffer: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess)
    let image = try #require(pixelBuffer)
    try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
    CVPixelBufferGetBaseAddress(image)?.storeBytes(of: pixel, as: UInt8.self)
    CVPixelBufferUnlockBaseAddress(image, [])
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
    let acceptsFrames = Mutex(true)
    let encoderPaused = Mutex(false)
    private let received = Mutex<[(timestamp: Int64, pixel: UInt8?)]>([])
    private let encoded = Mutex<[UInt8?]>([])
    var timestamps: [Int64] { received.withLock { $0.map(\.timestamp) } }
    var latestPixel: UInt8? { received.withLock { $0.last?.pixel } }
    var encodedPixels: [UInt8?] { encoded.withLock { $0 } }

    func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, onEncoded: (@Sendable () -> Void)?
    ) -> Bool {
        guard acceptsFrames.withLock({ $0 }) else { return false }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        let pixel = CVPixelBufferGetBaseAddress(buffer)?.load(as: UInt8.self)
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        received.withLock { $0.append((timestampNanoseconds, pixel)) }
        if !encoderPaused.withLock({ $0 }) {
            encoded.withLock { $0.append(pixel) }
            onEncoded?()
        }
        return true
    }
}
