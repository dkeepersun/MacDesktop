import CoreVideo
import Foundation
import OSLog
import Synchronization
@preconcurrency import WebRTC

// A callback can distinguish simultaneous encoders because WebRTC logs on the
// calling thread. Bind the observer only while its encoder can (re)create VideoToolbox.
package final class VideoEncoderLog: Sendable {
    private static let threadKey = "com.dkeepersun.macdesktop.videoEncoderLog"
    private static let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "video")
    private let mode = Mutex(VideoEncoderAcceleration.unknown)
    private let largestKeyFrame = Mutex<Int?>(nil)
    private let notice: @Sendable (String) -> Void

    package init(notice: (@Sendable (String) -> Void)? = nil) {
        self.notice = notice ?? { message in
            Self.logger.notice("\(message, privacy: .public)")
        }
    }

    package var acceleration: VideoEncoderAcceleration { mode.withLock { $0 } }
    var largestKeyFrameBytes: Int? { largestKeyFrame.withLock { $0 } }

    func recordKeyFrame(bytes: Int) {
        largestKeyFrame.withLock { $0 = max($0 ?? 0, bytes) }
    }

    package func receive(_ message: String) {
        let prefix = "Compression session created with hw accl "
        let line = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let result: VideoEncoderAcceleration
        let suffix: String
        if line.hasSuffix(prefix + "enabled") {
            result = .hardware
            suffix = "enabled"
        } else if line.hasSuffix(prefix + "disabled") {
            result = .software
            suffix = "disabled"
        } else {
            return
        }
        mode.withLock { $0 = result }
        notice(prefix + suffix)
    }

    func capturing<Result>(_ encode: () -> Result) -> Result {
        let values = Thread.current.threadDictionary
        let previous = values[Self.threadKey]
        values[Self.threadKey] = self
        defer { values[Self.threadKey] = previous }
        return encode()
    }

    @MainActor static let callbackLogger: RTCCallbackLogger = {
        let logger = RTCCallbackLogger()
        // Only the callback sink should emit Info; the native debug sink is unfiltered.
        RTCSetMinDebugLogLevel(.none)
        logger.severity = .info
        logger.start { @Sendable message in
            (Thread.current.threadDictionary[threadKey] as? VideoEncoderLog)?.receive(message)
        }
        return logger
    }()
}

// The native source keeps the buffer for full-resolution frames and translates their timestamps.
final class SharedDisplayVideoBuffer: RTCCVPixelBuffer {
    let options: SharedDisplayFrameOptions

    init(pixelBuffer: CVPixelBuffer, options: SharedDisplayFrameOptions) {
        self.options = options
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        super.init(pixelBuffer: pixelBuffer, adaptedWidth: width, adaptedHeight: height,
                   cropWidth: width, cropHeight: height, cropX: 0, cropY: 0)
    }
}

final class ObservedH264Encoder: RTCVideoEncoderH264 {
    private static let startupFrameRate: UInt32 = 6
    private static let refinementFrameRate: UInt32 = 12

    private struct PendingFrame {
        let timestamp: UInt32
        let options: SharedDisplayFrameOptions
    }

    private let log: VideoEncoderLog?
    private let refinementReceipts: VideoRefinementReceipts
    private let pendingFrames = Mutex<[PendingFrame]>([])
    // WebRTC applies encoder settings and submits frames on the encoder queue.
    private var targetBitrateKbit: UInt32 = 0
    private var targetFrameRate: UInt32 = 0
    private var appliedFrameRate: UInt32 = 0
    private var sparseFrameRateLimit: UInt32?
    private var firstTimestamp: Int64?
    private var previousTimestamp: Int64?

    init(codecInfo: RTCVideoCodecInfo, log: VideoEncoderLog?, refinementReceipts: VideoRefinementReceipts) {
        self.log = log
        self.refinementReceipts = refinementReceipts
        super.init(codecInfo: codecInfo)
    }

    override func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        targetBitrateKbit = settings.startBitrate
        targetFrameRate = settings.maxFramerate
        appliedFrameRate = targetFrameRate
        previousTimestamp = nil
        firstTimestamp = nil
        sparseFrameRateLimit = nil
        return capturing { super.startEncode(with: settings, numberOfCores: numberOfCores) }
    }

    private func capturing(_ encode: () -> Int) -> Int {
        if let log { return log.capturing(encode) }
        return encode()
    }

    private var effectiveFrameRate: UInt32 {
        min(targetFrameRate, sparseFrameRateLimit ?? targetFrameRate)
    }

    override func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        targetBitrateKbit = bitrateKbit
        targetFrameRate = framerate
        appliedFrameRate = effectiveFrameRate
        return super.setBitrate(bitrateKbit, framerate: appliedFrameRate)
    }

    override func setCallback(_ callback: RTCVideoEncoderCallback?) {
        guard let callback else {
            super.setCallback(nil)
            return
        }
        super.setCallback { [log, refinementReceipts, weak self] frame, info in
            let isKeyFrame = frame.frameType == .videoFrameKey
            if isKeyFrame {
                log?.recordKeyFrame(bytes: frame.buffer.count)
                // Key frames carry the SPS; tell the decoder the colours the host captured.
                frame.buffer = H264ColorVUI.rewriting(frame.buffer)
            }
            let options = self?.pendingFrames.withLock { pending -> SharedDisplayFrameOptions? in
                guard let index = pending.firstIndex(where: { $0.timestamp == frame.timeStamp }) else { return nil }
                return pending.remove(at: index).options
            }
            let meetsRequest = options?.forceKeyFrame != true || isKeyFrame
            let receiptID = meetsRequest ? options?.onDelivered.flatMap { refinementReceipts.register($0) } : nil
            let qp = frame.qp.intValue
            frame.buffer = H264FrameQP.attaching(qp, refinementAge: options?.refinementAge ?? .zero,
                                                 receiptID: receiptID, to: frame.buffer)
            let accepted = callback(frame, info)
            if accepted, meetsRequest { options?.onEncoded?((0...51).contains(qp) ? qp : nil) }
            return accepted
        }
    }

    override func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: (any RTCCodecSpecificInfo)?,
                         frameTypes: [NSNumber]) -> Int {
        let options = (frame.buffer as? SharedDisplayVideoBuffer)?.options
        let timestamp = frame.timeStampNs
        let refinementInterval = 1_000_000_000 / Int64(Self.refinementFrameRate)
        let gap = previousTimestamp.map { timestamp - $0 }
        let firstTimestamp = self.firstTimestamp ?? timestamp
        self.firstTimestamp = firstTimestamp
        previousTimestamp = timestamp
        let isolated = gap.map { $0 >= refinementInterval } ?? true
        let refining = (options?.refinementAge ?? .zero) > .zero
        let starting = timestamp - firstTimestamp < 1_000_000_000
        if isolated || refining {
            sparseFrameRateLimit = starting ? Self.startupFrameRate : Self.refinementFrameRate
        } else {
            sparseFrameRateLimit = nil
        }
        // Give sparse updates a larger per-frame budget at WebRTC's bitrate target.
        // The next closely spaced capture restores WebRTC's requested frame rate.
        if appliedFrameRate != effectiveFrameRate {
            appliedFrameRate = effectiveFrameRate
            _ = super.setBitrate(targetBitrateKbit, framerate: appliedFrameRate)
        }
        if let options {
            pendingFrames.withLock {
                if $0.count == recentVideoFrameLimit { $0.removeFirst() }
                $0.append(.init(timestamp: UInt32(bitPattern: frame.timeStamp), options: options))
            }
        }
        let frameTypes = options?.forceKeyFrame == true
            ? [NSNumber(value: RTCFrameType.videoFrameKey.rawValue)] : frameTypes
        return capturing { super.encode(frame, codecSpecificInfo: info, frameTypes: frameTypes) }
    }
}
