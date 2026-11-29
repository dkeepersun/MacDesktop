import CoreVideo
import Foundation
import Metal
@testable import RemoteCore
import simd
import Synchronization
import Testing
@preconcurrency import WebRTC

private let videoToolboxAvailable = ProcessInfo.processInfo.environment["CODEX_SANDBOX"] != "seatbelt"

/// Builds an Annex B access unit around one SPS RBSP (emulation prevention applied by hand where needed).
private func accessUnit(sps: [UInt8], then slice: [UInt8] = [0x65, 0x88, 0x84]) -> Data {
    Data([0, 0, 0, 1, 0x27] + sps + [0, 0, 0, 1] + slice)
}

// The SPS VideoToolbox writes for 640×360 `420v` input (constrained baseline, level 4.2): no VUI.
private let baselineSPSWithoutVUI: [UInt8] = [0x42, 0x00, 0x2A, 0xAB, 0x40, 0x50, 0x17, 0xFC, 0xA8]

@Test func rewritingAddsTheColourDescriptionToAnSPSWithoutVUI() throws {
    #expect(H264ColorVUI.description(in: accessUnit(sps: baselineSPSWithoutVUI)) == nil)
    let rewritten = H264ColorVUI.rewriting(accessUnit(sps: baselineSPSWithoutVUI))
    #expect(H264ColorVUI.description(in: rewritten) == .init(fullRange: false, primaries: 1, transfer: 13, matrix: 1))
    // The slice after the SPS is untouched.
    #expect(rewritten.suffix(3) == Data([0x65, 0x88, 0x84]))
    // Rewriting again changes nothing.
    #expect(H264ColorVUI.rewriting(rewritten) == rewritten)
}

@Test @MainActor func rewritingKeepsFullRangeAndTheRestOfAnExistingVUI() throws {
    let encoder = videoToolboxAvailable ? try encodeOneFrame(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                             rewrite: false) : nil
    guard let encoder else { return }
    // VideoToolbox writes full range with unspecified colours for `420f`.
    #expect(H264ColorVUI.description(in: encoder) == .init(fullRange: true, primaries: 2, transfer: 2, matrix: 2))
    let rewritten = H264ColorVUI.rewriting(encoder)
    #expect(H264ColorVUI.description(in: rewritten) == .init(fullRange: true, primaries: 1, transfer: 13, matrix: 1))
}

@Test func accessUnitsWithoutAnSPSAreUnchanged() {
    let slice = Data([0, 0, 0, 1, 0x41, 0x9A, 0x00, 0x00, 0x03, 0x01])
    #expect(H264ColorVUI.rewriting(slice) == slice)
    let garbage = Data([0, 0, 1, 0x67, 0xFF])
    #expect(H264ColorVUI.rewriting(garbage) == Data([0, 0, 0, 1, 0x67, 0xFF]))
}

/// Encodes one key frame of the given format through the host's encoder and returns its Annex B bytes.
@MainActor private func encodeOneFrame(pixelFormat: OSType, rewrite: Bool = true) throws -> Data {
    WebRTCSessionFactory.initializeWebRTC()
    let info = RTCVideoCodecInfo(name: "H264", parameters: [
        "profile-level-id": "42e02a", "level-asymmetry-allowed": "1", "packetization-mode": "1",
    ])
    let encoder: RTCVideoEncoderH264 = rewrite
        ? ObservedH264Encoder(codecInfo: info, log: nil, refinementReceipts: VideoRefinementReceipts())
        : RTCVideoEncoderH264(codecInfo: info)
    let settings = RTCVideoEncoderSettings()
    settings.name = "H264"
    settings.width = 640
    settings.height = 360
    settings.startBitrate = 2_000
    settings.maxBitrate = 4_000
    settings.maxFramerate = 30
    settings.mode = .screensharing
    let encoded = Mutex<Data?>(nil)
    encoder.setCallback { @Sendable image, _ in
        encoded.withLock { $0 = $0 ?? image.buffer }
        return true
    }
    #expect(encoder.startEncode(with: settings, numberOfCores: 1) == 0)
    defer { _ = encoder.release() }

    var pixels: CVPixelBuffer?
    try #require(CVPixelBufferCreate(nil, 640, 360, pixelFormat, nil, &pixels) == kCVReturnSuccess)
    let buffer = try #require(pixels)
    fill(buffer, y: 128, cb: 128, cr: 128)
    let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0, timeStampNs: 1_000_000)
    #expect(encoder.encode(frame, codecSpecificInfo: nil,
                           frameTypes: [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)]) == 0)
    let deadline = Date().addingTimeInterval(5)
    while encoded.withLock({ $0 }) == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    return try #require(encoded.withLock { $0 })
}

private func fill(_ buffer: CVPixelBuffer, y: UInt8, cb: UInt8, cr: UInt8) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    memset(luma, Int32(y), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * CVPixelBufferGetHeightOfPlane(buffer, 0))
    let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
    for index in 0..<(CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1) / 2) {
        chroma[index * 2] = cb
        chroma[index * 2 + 1] = cr
    }
}

@Test(.timeLimit(.minutes(1)), .enabled(if: videoToolboxAvailable, "VideoToolbox is unavailable in the Codex sandbox"))
@MainActor func hostEncoderDescribesVideoRangeCaptureAsBT709() throws {
    let plain = try encodeOneFrame(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, rewrite: false)
    let sps = try #require(H264ColorVUI.nalUnits(in: plain).first { $0.type == 7 })
    // Guards the fixture above: VideoToolbox still writes this SPS, without any VUI.
    #expect(Array(sps.payload.dropFirst()) == baselineSPSWithoutVUI)
    #expect(H264ColorVUI.description(in: plain) == nil)
    let encoded = try encodeOneFrame(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    #expect(H264ColorVUI.description(in: encoded) == .init(fullRange: false, primaries: 1, transfer: 13, matrix: 1))
}

@Test(.timeLimit(.minutes(1)), .enabled(if: videoToolboxAvailable, "VideoToolbox is unavailable in the Codex sandbox"))
@MainActor func controllerDecodesTheHostStreamWithBT709Attachments() throws {
    let encoded = try encodeOneFrame(pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    let decoder = RTCVideoDecoderH264()
    // Read the attachments on the decoder's thread; the buffer itself is not Sendable.
    let decoded = Mutex<[String: String]?>(nil)
    decoder.setCallback { @Sendable frame in
        guard let buffer = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
        var attachments: [String: String] = [:]
        for key in [kCVImageBufferYCbCrMatrixKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey] {
            attachments[key as String] = CVBufferCopyAttachment(buffer, key, nil) as? String
        }
        decoded.withLock { $0 = $0 ?? attachments }
    }
    #expect(decoder.startDecode(withNumberOfCores: 1) == 0)
    defer { _ = decoder.release() }
    let image = RTCEncodedImage()
    image.buffer = encoded
    image.encodedWidth = 640
    image.encodedHeight = 360
    image.frameType = .videoFrameKey
    image.timeStamp = 90
    #expect(decoder.decode(image, missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0) == 0)
    let deadline = Date().addingTimeInterval(5)
    while decoded.withLock({ $0 }) == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    let attachments = try #require(decoded.withLock { $0 })
    func attachment(_ key: CFString) -> String? { attachments[key as String] }
    #expect(attachment(kCVImageBufferYCbCrMatrixKey) == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    #expect(attachment(kCVImageBufferColorPrimariesKey) == kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
    #expect(attachment(kCVImageBufferTransferFunctionKey) == kCVImageBufferTransferFunction_sRGB as String)
}

// MARK: - Controller rendering

/// Encodes sRGB-encoded R′G′B′ (0…255) to 8-bit Y′CbCr with the given matrix and range, as VideoToolbox does.
private func ycbcr(_ rgb: SIMD3<Float>, kr: Float, kb: Float, fullRange: Bool) -> (y: UInt8, cb: UInt8, cr: UInt8) {
    let value = rgb / 255
    let y = kr * value.x + (1 - kr - kb) * value.y + kb * value.z
    let cb = (value.z - y) / (2 * (1 - kb)), cr = (value.x - y) / (2 * (1 - kr))
    func byte(_ v: Float) -> UInt8 { UInt8(max(0, min(255, v.rounded()))) }
    return fullRange
        ? (byte(y * 255), byte(cb * 255 + 128), byte(cr * 255 + 128))
        : (byte(16 + y * 219), byte(128 + cb * 224), byte(128 + cr * 224))
}

private let testColours: [SIMD3<Float>] = [
    [0, 0, 0], [255, 255, 255], [118, 118, 118], [255, 0, 0], [0, 255, 0], [0, 0, 255], [4, 4, 4], [251, 251, 251],
]

@Test(arguments: [true, false])
func conversionRestoresBT709ColoursWithinTwoLevels(fullRange: Bool) {
    let conversion = YCbCrConversion(matrix: .bt709, fullRange: fullRange)
    for colour in testColours {
        let sample = ycbcr(colour, kr: 0.2126, kb: 0.0722, fullRange: fullRange)
        let rgb = conversion.rgb(y: Float(sample.y) / 255, cb: Float(sample.cb) / 255, cr: Float(sample.cr) / 255)
        let restored = (simd_clamp(rgb, .zero, .one) * 255).rounded(.toNearestOrEven)
        #expect(simd_reduce_max(abs(restored - colour)) <= 2, "\(colour) came back as \(restored)")
    }
}

@Test func theOldBT601RendererShiftedBT709Red() {
    // The documented bug: BT.709 red read with BT.601 coefficients.
    let sample = ycbcr([255, 0, 0], kr: 0.2126, kb: 0.0722, fullRange: true)
    let wrong = YCbCrConversion(matrix: .bt601, fullRange: true)
        .rgb(y: Float(sample.y) / 255, cb: Float(sample.cb) / 255, cr: Float(sample.cr) / 255)
    // docs/video-color-pipeline.md measured red as (233, 0, 2) through libwebrtc's renderer.
    #expect(abs(wrong.x * 255 - 233) < 3)
    let right = YCbCrConversion(matrix: .bt709, fullRange: true)
        .rgb(y: Float(sample.y) / 255, cb: Float(sample.cb) / 255, cr: Float(sample.cr) / 255)
    #expect(simd_reduce_max(abs(simd_clamp(right, .zero, .one) - [1, 0, 0])) < 0.01)
}

@Test func conversionFollowsTheBufferMatrixAndRange() throws {
    for (format, fullRange) in [(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, true),
                                (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, false)] {
        var pixels: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 16, 16, format, nil, &pixels) == kCVReturnSuccess)
        let buffer = try #require(pixels)
        #expect(YCbCrConversion(buffer) == .init(matrix: .bt709, fullRange: fullRange))
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                              .shouldPropagate)
        #expect(YCbCrConversion(buffer) == .init(matrix: .bt601, fullRange: fullRange))
    }
}

@Test(.timeLimit(.minutes(1)), .enabled(if: MTLCreateSystemDefaultDevice() != nil, "needs Metal"))
@MainActor func rendererDrawsDecodedBT709ColoursCorrectly() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let pipeline = try #require(SharedDisplayRenderer.Pipeline(device: device, pixelFormat: .bgra8Unorm))
    for colour in testColours {
        for fullRange in [true, false] {
            var pixels: CVPixelBuffer?
            let format = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            try #require(CVPixelBufferCreate(nil, 32, 32, format, attributes, &pixels) == kCVReturnSuccess)
            let buffer = try #require(pixels)
            let sample = ycbcr(colour, kr: 0.2126, kb: 0.0722, fullRange: fullRange)
            fill(buffer, y: sample.y, cb: sample.cb, cr: sample.cr)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                                  .shouldPropagate)

            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 8, height: 8,
                                                                      mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .shared
            let target = try #require(device.makeTexture(descriptor: descriptor))
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0, timeStampNs: 0)
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let drawn = pipeline.draw(frame, to: target, present: nil) { done.resume() }
                if !drawn { done.resume() }
            }
            var bgra = [UInt8](repeating: 0, count: 4)
            target.getBytes(&bgra, bytesPerRow: 32, from: MTLRegionMake2D(4, 4, 1, 1), mipmapLevel: 0)
            let drawn = SIMD3<Float>(Float(bgra[2]), Float(bgra[1]), Float(bgra[0]))
            #expect(simd_reduce_max(abs(drawn - colour)) <= 2, "\(colour) drew as \(drawn), full range \(fullRange)")
        }
    }
}
