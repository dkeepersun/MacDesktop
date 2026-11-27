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

final class ObservedH264Encoder: RTCVideoEncoderH264 {
    private let log: VideoEncoderLog

    init(codecInfo: RTCVideoCodecInfo, log: VideoEncoderLog) {
        self.log = log
        super.init(codecInfo: codecInfo)
    }

    override func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        log.capturing { super.startEncode(with: settings, numberOfCores: numberOfCores) }
    }

    override func setCallback(_ callback: RTCVideoEncoderCallback?) {
        guard let callback else {
            super.setCallback(nil)
            return
        }
        super.setCallback { [log] frame, info in
            if frame.frameType == .videoFrameKey { log.recordKeyFrame(bytes: frame.buffer.count) }
            return callback(frame, info)
        }
    }

    override func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: (any RTCCodecSpecificInfo)?,
                         frameTypes: [NSNumber]) -> Int {
        log.capturing { super.encode(frame, codecSpecificInfo: info, frameTypes: frameTypes) }
    }
}
