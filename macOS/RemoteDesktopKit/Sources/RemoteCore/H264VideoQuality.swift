import Foundation
import Synchronization
@preconcurrency import WebRTC

// Encoded frames the host and controller keep matching to their options, QP or receipt; older ones are dropped.
let recentVideoFrameLimit = 16

enum H264FrameQP {
    struct Sample {
        let qp: Int
        let refinementAge: Duration
        let receiptID: UInt32?

        init(qp: Int, refinementAge: Duration, receiptID: UInt32? = nil) {
            self.qp = qp
            self.refinementAge = refinementAge
            self.receiptID = receiptID
        }
    }

    // Annex B SEI user_data_unregistered: UUID, QP, and milliseconds since the original image capture.
    // A final receipt ID is present only when the controller opened the refinement channel.
    // Base-255 digits offset by one keep the payload free of zero bytes.
    private static let ageByteCount = 4
    private static let receiptByteCount = 5
    private static let maximumAgeMilliseconds = 255 * 255 * 255 * 255 - 1
    private static let header = Data([0, 0, 1, 6, 5])
    private static let uuid = Data([
        0xe8, 0xe2, 0xea, 0x73, 0xfb, 0x8d, 0x49, 0xa9,
        0x97, 0xcb, 0xa7, 0x64, 0x34, 0x24, 0x85, 0x98,
    ])
    private static let basePayloadSize = 16 + 1 + ageByteCount

    static func attaching(_ qp: Int, refinementAge: Duration, receiptID: UInt32? = nil, to frame: Data) -> Data {
        guard (0...51).contains(qp) else { return frame }
        let (seconds, attoseconds) = refinementAge.components
        let age = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
        let ageMilliseconds = Int(min(Double(maximumAgeMilliseconds), max(0, age.rounded())))
        let payloadSize = basePayloadSize + (receiptID == nil ? 0 : receiptByteCount)
        var result = Data([0])
        result.reserveCapacity(8 + payloadSize + frame.count)
        result.append(header)
        result.append(UInt8(payloadSize))
        result.append(uuid)
        result.append(UInt8(qp + 1))
        appendDigits(of: ageMilliseconds, count: ageByteCount, to: &result)
        if let receiptID { appendDigits(of: Int(receiptID), count: receiptByteCount, to: &result) }
        result.append(0x80) // rbsp_trailing_bits
        result.append(frame)
        return result
    }

    private static func appendDigits(of value: Int, count: Int, to data: inout Data) {
        var remaining = value
        for _ in 0..<count {
            data.append(UInt8(remaining % 255) + 1)
            remaining /= 255
        }
    }

    static func read(from frame: Data) -> Sample? {
        // The encoder places this before the picture. WebRTC may insert SPS/PPS before it.
        guard let marker = frame.prefix(1_024).range(of: uuid) else { return nil }
        let sizeIndex = marker.lowerBound - 1
        let start = sizeIndex - header.count
        guard start >= frame.startIndex, frame[start..<sizeIndex].elementsEqual(header) else { return nil }
        let payloadSize = Int(frame[sizeIndex])
        guard payloadSize == basePayloadSize || payloadSize == basePayloadSize + receiptByteCount else { return nil }
        let payload = marker.upperBound
        let ageEnd = payload + 1 + ageByteCount
        let trailingBits = marker.lowerBound + payloadSize
        guard trailingBits < frame.endIndex, frame[trailingBits] == 0x80 else { return nil }
        let qp = Int(frame[payload]) - 1
        guard (0...51).contains(qp), let age = readDigits(frame[(payload + 1)..<ageEnd]) else { return nil }
        let receiptID: UInt32?
        if ageEnd < trailingBits {
            guard let id = readDigits(frame[ageEnd..<trailingBits]), let parsed = UInt32(exactly: id) else { return nil }
            receiptID = parsed
        } else {
            receiptID = nil
        }
        return Sample(qp: qp, refinementAge: .milliseconds(age), receiptID: receiptID)
    }

    private static func readDigits(_ bytes: Data) -> Int? {
        guard bytes.allSatisfy({ $0 != 0 }) else { return nil }
        return bytes.reversed().reduce(0) { $0 * 255 + Int($1) - 1 }
    }
}

final class H264VideoQuality: Sendable {
    // The low quality-scaling threshold of WebRTC's VideoToolbox H.264 encoder.
    private static let clearQPThreshold = 28.0
    // H.264 RTP timestamps run at 90 kHz. Use the sender's clock to detect a 750 ms content gap.
    private static let idleContentGapTicks: Int32 = 67_500
    private static let ambiguousRTPGap = Duration.seconds(Int64(Int32.max) / 90_000)

    private struct PendingFrame {
        let timestamp: UInt32
        let sequence: UInt64
        let sample: H264FrameQP.Sample?
        let arrivedAt: ContinuousClock.Instant
        let captureAge: Duration?
    }

    private struct State {
        var closed = false
        var connectedAt: ContinuousClock.Instant?
        var startedAt: ContinuousClock.Instant?
        var startIsEstimated = false
        var startContentTimestamp: UInt32?
        var lastContentTimestamp: UInt32?
        var lastMappedCapture: ContinuousClock.Instant?
        var nextSequence: UInt64 = 0
        var lastDecodedSequence: UInt64?
        var pending: [PendingFrame] = []
        var qp: Int?
        var averageQP: Double?
        var clearAt: ContinuousClock.Instant?
    }

    private let state = Mutex(State())
    let refinementReceipts = AsyncStream.makeStream(of: UInt32.self, bufferingPolicy: .bufferingNewest(1))

    var snapshot: PeerStatistics.DecodedVideoQuality? {
        state.withLock { state in
            guard let qp = state.qp, let averageQP = state.averageQP else { return nil }
            let duration = state.startedAt.flatMap { start in state.clearAt.map { start.duration(to: $0) } }
            return .init(qp: qp, averageQP: averageQP, clarityDuration: duration,
                         isClarityDurationEstimated: state.startIsEstimated, measuredFrom: state.startedAt)
        }
    }

    func connectionChanged(_ connection: RTCPeerConnectionState, at now: ContinuousClock.Instant = .now) {
        guard connection == .connected else { return }
        state.withLock {
            guard !$0.closed, $0.connectedAt == nil else { return }
            $0.connectedAt = now
            $0.startedAt = now
        }
    }

    func close() {
        state.withLock { $0 = State(closed: true) }
        refinementReceipts.continuation.finish()
    }

    func submit(timestamp: UInt32, sample: H264FrameQP.Sample?, captureAge: Duration?, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            guard state.connectedAt != nil, !state.pending.contains(where: { $0.timestamp == timestamp }) else { return }
            if state.pending.count == recentVideoFrameLimit { state.pending.removeFirst() }
            state.pending.append(.init(timestamp: timestamp, sequence: state.nextSequence, sample: sample,
                                       arrivedAt: now, captureAge: captureAge))
            state.nextSequence += 1
        }
    }

    func discard(timestamp: UInt32) {
        state.withLock { $0.pending.removeAll { $0.timestamp == timestamp } }
    }

    func decoded(timestamp: UInt32, at now: ContinuousClock.Instant = .now) {
        let receiptID = state.withLock { state -> UInt32? in
            guard let connectedAt = state.connectedAt,
                  let index = state.pending.firstIndex(where: { $0.timestamp == timestamp }) else { return nil }
            let frame = state.pending.remove(at: index)
            if let last = state.lastDecodedSequence, frame.sequence <= last { return frame.sample?.receiptID }
            state.lastDecodedSequence = frame.sequence
            if let sample = frame.sample {
                let age = sample.refinementAge.components
                let ticks = age.seconds * 90_000 + age.attoseconds / 1_000_000_000_000_000 * 90
                let originalTimestamp = timestamp &- UInt32(truncatingIfNeeded: ticks)
                let arrivalEstimate = max(connectedAt, frame.arrivedAt - sample.refinementAge)
                let mappedCapture = frame.captureAge.flatMap { age in
                    let capturedAt = frame.arrivedAt - age - sample.refinementAge
                    return age >= .zero && capturedAt >= connectedAt ? capturedAt : nil
                }
                let gapTicks = state.lastContentTimestamp.map { Int32(bitPattern: originalTimestamp &- $0) } ?? 0
                // The mapped time also disambiguates video timestamp wrap after hours of inactivity.
                let longGap = state.lastMappedCapture.flatMap { last in mappedCapture.map { last.duration(to: $0) } }
                let mayHaveWrapped = (longGap ?? .zero) >= Self.ambiguousRTPGap
                if gapTicks >= Self.idleContentGapTicks || mayHaveWrapped {
                    state.startedAt = mappedCapture ?? arrivalEstimate
                    state.startIsEstimated = mappedCapture == nil
                    state.startContentTimestamp = originalTimestamp
                    state.qp = nil
                    state.clearAt = nil
                } else if state.startIsEstimated, let startTimestamp = state.startContentTimestamp, let mappedCapture,
                          abs(Int64(Int32(bitPattern: originalTimestamp &- startTimestamp))) <= 90,
                          mappedCapture <= (state.clearAt ?? now) {
                    // A later refinement can supply the clock mapping for the same image.
                    state.startedAt = mappedCapture
                    state.startIsEstimated = false
                }
                if gapTicks >= 0 || mayHaveWrapped {
                    state.lastContentTimestamp = originalTimestamp
                    state.lastMappedCapture = mappedCapture
                }
            }
            // Use two consecutive samples so a single low-QP inter frame does not hide a poor first frame.
            state.averageQP = frame.sample.map { sample in
                let qp = sample.qp
                return state.qp.map { Double($0 + qp) / 2 } ?? Double(qp)
            }
            state.qp = frame.sample?.qp
            if state.clearAt == nil, let average = state.averageQP, average < Self.clearQPThreshold {
                state.clearAt = now
            }
            return frame.sample?.receiptID
        }
        if let receiptID { refinementReceipts.continuation.yield(receiptID) }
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
        let captureAge: Duration? = image.ntpTimeMs > 0 && age >= 0 ? .seconds(age) : nil
        quality.submit(timestamp: timestamp, sample: H264FrameQP.read(from: image.buffer), captureAge: captureAge)
        let result = super.decode(image, missingFrames: missingFrames,
                                  codecSpecificInfo: codecSpecificInfo, renderTimeMs: renderTimeMs)
        if result < 0 { quality.discard(timestamp: timestamp) }
        return result
    }
}
