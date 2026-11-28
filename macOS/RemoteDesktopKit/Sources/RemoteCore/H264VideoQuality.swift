import Foundation
import Synchronization
@preconcurrency import WebRTC

enum H264FrameQP {
    struct Sample {
        let qp: Int
        let refinementAge: Duration
    }

    // Annex B SEI user_data_unregistered: UUID, QP, and milliseconds since the original image capture.
    // Base-255 digits offset by one keep the payload free of zero bytes.
    private static let ageByteCount = 4
    private static let maximumAgeMilliseconds = 255 * 255 * 255 * 255 - 1
    private static let marker = Data([
        0, 0, 1, 6, 5, 21,
        0xe8, 0xe2, 0xea, 0x73, 0xfb, 0x8d, 0x49, 0xa9,
        0x97, 0xcb, 0xa7, 0x64, 0x34, 0x24, 0x85, 0x98,
    ])

    static func attaching(_ qp: Int, refinementAge: Duration, to frame: Data) -> Data {
        guard (0...51).contains(qp) else { return frame }
        let (seconds, attoseconds) = refinementAge.components
        let age = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
        var remainingAge = Int(min(Double(maximumAgeMilliseconds), max(0, age.rounded())))
        var result = Data([0])
        result.reserveCapacity(29 + frame.count)
        result.append(marker)
        result.append(UInt8(qp + 1))
        for _ in 0..<ageByteCount {
            result.append(UInt8(remainingAge % 255) + 1)
            remainingAge /= 255
        }
        result.append(0x80) // rbsp_trailing_bits
        result.append(frame)
        return result
    }

    static func read(from frame: Data) -> Sample? {
        // The encoder places this before the picture. WebRTC may insert SPS/PPS before it.
        guard let payload = frame.prefix(1_024).range(of: marker)?.upperBound else { return nil }
        let trailingBits = payload + 1 + ageByteCount
        guard trailingBits < frame.endIndex, frame[trailingBits] == 0x80 else { return nil }
        let qp = Int(frame[payload]) - 1
        let ageBytes = frame[(payload + 1)..<trailingBits]
        guard (0...51).contains(qp), ageBytes.allSatisfy({ $0 != 0 }) else { return nil }
        let ageMilliseconds = ageBytes.reversed().reduce(0) { $0 * 255 + Int($1) - 1 }
        return Sample(qp: qp, refinementAge: .milliseconds(ageMilliseconds))
    }
}

final class H264VideoQuality: Sendable {
    // The low quality-scaling threshold of WebRTC's VideoToolbox H.264 encoder.
    private static let clearQPThreshold = 28.0
    private static let idleContentGap = Duration.milliseconds(750)

    private struct PendingFrame {
        let timestamp: UInt32
        let sequence: UInt64
        let qp: Int?
    }

    private struct State {
        var connected = false
        var startedAt: ContinuousClock.Instant?
        var lastContent: ContinuousClock.Instant?
        var nextSequence: UInt64 = 0
        var lastDecodedSequence: UInt64?
        var pending: [PendingFrame] = []
        var qp: Int?
        var averageQP: Double?
        var clarityDuration: Duration?
    }

    private let state = Mutex(State())

    var snapshot: PeerStatistics.DecodedVideoQuality? {
        state.withLock {
            guard let qp = $0.qp, let averageQP = $0.averageQP else { return nil }
            return .init(qp: qp, averageQP: averageQP, clarityDuration: $0.clarityDuration, measuredFrom: $0.startedAt)
        }
    }

    func connected(at now: ContinuousClock.Instant = .now) {
        state.withLock {
            guard !$0.connected else { return }
            $0 = State(connected: true, startedAt: now)
        }
    }

    func disconnected() {
        state.withLock { $0 = State() }
    }

    func submit(timestamp: UInt32, sample: H264FrameQP.Sample?, captureAge: Duration?, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            guard state.connected, !state.pending.contains(where: { $0.timestamp == timestamp }) else { return }
            if let sample {
                let capturedAt = now - (captureAge ?? .zero) - sample.refinementAge
                if let lastContent = state.lastContent, lastContent.duration(to: capturedAt) >= Self.idleContentGap {
                    state.startedAt = capturedAt
                    state.qp = nil
                    state.averageQP = nil
                    state.clarityDuration = nil
                    state.pending.removeAll(keepingCapacity: true)
                }
                state.lastContent = max(capturedAt, state.lastContent ?? capturedAt)
            }
            if state.pending.count == 16 { state.pending.removeFirst() }
            state.pending.append(.init(timestamp: timestamp, sequence: state.nextSequence, qp: sample?.qp))
            state.nextSequence += 1
        }
    }

    func discard(timestamp: UInt32) {
        state.withLock { $0.pending.removeAll { $0.timestamp == timestamp } }
    }

    func decoded(timestamp: UInt32, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            guard let index = state.pending.firstIndex(where: { $0.timestamp == timestamp }) else { return }
            let frame = state.pending.remove(at: index)
            if let last = state.lastDecodedSequence, frame.sequence <= last { return }
            state.lastDecodedSequence = frame.sequence
            // Use two consecutive samples so a single low-QP inter frame does not hide a poor first frame.
            state.averageQP = frame.qp.map { qp in
                state.qp.map { Double($0 + qp) / 2 } ?? Double(qp)
            }
            state.qp = frame.qp
            if state.clarityDuration == nil, let average = state.averageQP, average < Self.clearQPThreshold {
                state.clarityDuration = state.startedAt?.duration(to: now)
            }
        }
    }
}

final class ObservedH264Decoder: RTCVideoDecoderH264 {
    private let quality: H264VideoQuality

    init(quality: H264VideoQuality) {
        self.quality = quality
        super.init()
    }

    override func setCallback(_ callback: @escaping RTCVideoDecoderCallback) {
        super.setCallback { [quality] frame in
            quality.decoded(timestamp: UInt32(bitPattern: frame.timeStamp))
            callback(frame)
        }
    }

    override func decode(_ image: RTCEncodedImage, missingFrames: Bool,
                         codecSpecificInfo: (any RTCCodecSpecificInfo)?, renderTimeMs: Int64) -> Int {
        let timestamp = image.timeStamp
        // The RTP receiver maps the frame's capture time to the receiver NTP clock using RTCP reports.
        // Before those arrive, the decoder's local arrival time is the earliest available timestamp.
        let ntpNow = Date().timeIntervalSince1970 + 2_208_988_800
        let age = ntpNow - Double(image.ntpTimeMs) / 1_000
        let captureAge: Duration? = (0...5).contains(age) ? .seconds(age) : nil
        quality.submit(timestamp: timestamp, sample: H264FrameQP.read(from: image.buffer), captureAge: captureAge)
        let result = super.decode(image, missingFrames: missingFrames,
                                  codecSpecificInfo: codecSpecificInfo, renderTimeMs: renderTimeMs)
        if result < 0 { quality.discard(timestamp: timestamp) }
        return result
    }
}
