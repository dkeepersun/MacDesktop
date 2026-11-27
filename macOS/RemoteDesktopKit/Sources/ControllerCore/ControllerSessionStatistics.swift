import Foundation
import RemoteCore

public struct ControllerSessionStatistics: Sendable {
    public let framesPerSecond: Double?
    public let bitrateBitsPerSecond: Double?
    public let packetLoss: Double?
    public let roundTripTimeMilliseconds: Double?
    public let path: ICEConnectionPath?
    public let jitterBufferMilliseconds: Double?
    public let decodeMilliseconds: Double?
    public let processingMilliseconds: Double?
    public let estimatedLatencyMilliseconds: Double?
    private let renderIntervalMilliseconds: Double?
    private let framesDropped: Double?
    private let freezeCount: Double?
    private let totalFreezesDuration: Double?
    private let decoderImplementation: String?
    private let hostVideo: HostVideoDiagnostics?
    private let localNetworkInterface: VideoNetworkInterface?

    init(
        report: PeerStatistics, previousVideo: PeerStatistics.InboundVideo?,
        hostVideo: HostVideoDiagnostics?, renderIntervalSeconds: Double?
    ) {
        let pair = report.selectedCandidatePair
        roundTripTimeMilliseconds = pair?.roundTripTimeSeconds.map { $0 * 1_000 }
        path = pair?.path
        localNetworkInterface = pair?.localNetworkInterface
        self.hostVideo = hostVideo

        let video = report.inboundVideo
        jitterBufferMilliseconds = averageMilliseconds(video?.jitterBufferDelay, count: video?.jitterBufferEmittedCount)
        decodeMilliseconds = averageMilliseconds(video?.totalDecodeTime, count: video?.framesDecoded)
        processingMilliseconds = averageMilliseconds(video?.totalProcessingDelay, count: video?.framesDecoded)
        framesDropped = video?.framesDropped
        freezeCount = video?.freezeCount
        totalFreezesDuration = video?.totalFreezesDuration
        decoderImplementation = video?.decoderImplementation
        renderIntervalMilliseconds = renderIntervalSeconds.flatMap {
            let milliseconds = $0 * 1_000
            return milliseconds.isFinite && milliseconds > 0 ? milliseconds : nil
        }

        if let encode = hostVideo?.encodeMilliseconds, let rtt = roundTripTimeMilliseconds,
           let jitter = jitterBufferMilliseconds, let decode = decodeMilliseconds, let render = renderIntervalMilliseconds {
            // Processing already spans buffering and decoding.
            let estimate = encode + rtt / 2 + jitter + decode + render
            estimatedLatencyMilliseconds = estimate.isFinite ? estimate : nil
        } else {
            estimatedLatencyMilliseconds = nil
        }

        guard let video, let previousVideo, video.id == previousVideo.id,
              video.timestampSeconds > previousVideo.timestampSeconds else {
            framesPerSecond = report.inboundVideo?.framesPerSecond
            bitrateBitsPerSecond = nil
            packetLoss = nil
            return
        }

        let elapsed = video.timestampSeconds - previousVideo.timestampSeconds
        func change(_ metric: KeyPath<PeerStatistics.InboundVideo, Double?>) -> Double? {
            guard let first = previousVideo[keyPath: metric], let last = video[keyPath: metric] else { return nil }
            return last - first
        }

        framesPerSecond = video.framesPerSecond ?? change(\.framesDecoded).flatMap { $0 >= 0 ? $0 / elapsed : nil }
        bitrateBitsPerSecond = change(\.bytesReceived).flatMap { $0 >= 0 ? $0 * 8 / elapsed : nil }
        if let received = change(\.packetsReceived), received >= 0, let lost = change(\.packetsLost) {
            // Late or duplicate packets can reduce WebRTC's cumulative loss estimate.
            let lost = max(0, lost)
            let total = received + lost
            packetLoss = total > 0 ? lost / total : nil
        } else {
            packetLoss = nil
        }
    }

    public func connectionFields(inputEchoRTT: InputEchoRTT?) -> [(label: String, value: String)] {
        let pathLabel: String = switch path {
        case .direct: "直连"
        case .relay: "中继"
        case nil: "—"
        }
        return [
            ("帧率", diagnosticValue(framesPerSecond, unit: "fps")),
            ("码率", diagnosticValue(bitrateBitsPerSecond.map { $0 / 1_000_000 }, unit: "Mb/s")),
            ("丢包", packetLoss?.formatted(.percent.precision(.fractionLength(1))) ?? "—"),
            ("WebRTC RTT", diagnosticValue(roundTripTimeMilliseconds, unit: "ms")),
            ("连接路径", pathLabel),
            ("输入回显平均", Self.format(inputEchoRTT?.average)),
            ("输入回显最大", Self.format(inputEchoRTT?.maximum)),
        ]
    }

    public var videoLatencyFields: [(label: String, value: String)] {
        latencyFields + [("编码器", (hostVideo?.encoderAcceleration ?? .unknown).label)]
    }

    private var latencyFields: [(label: String, value: String)] {
        [
            ("估算单程延迟", diagnosticValue(estimatedLatencyMilliseconds, unit: "ms")),
            ("主机编码", diagnosticValue(hostVideo?.encodeMilliseconds, unit: "ms")),
            ("网络单程估算", diagnosticValue(roundTripTimeMilliseconds.map { $0 / 2 }, unit: "ms")),
            ("抖动缓冲", diagnosticValue(jitterBufferMilliseconds, unit: "ms")),
            ("解码", diagnosticValue(decodeMilliseconds, unit: "ms")),
            ("处理", diagnosticValue(processingMilliseconds, unit: "ms")),
            ("渲染一帧估算", diagnosticValue(renderIntervalMilliseconds, unit: "ms")),
            ("累计丢帧", diagnosticValue(framesDropped)),
            ("卡顿次数", diagnosticValue(freezeCount)),
            ("卡顿总时长", diagnosticValue(totalFreezesDuration, unit: "s")),
            ("解码器", decoderImplementation ?? "—"),
        ]
    }

    public func diagnosticsText(inputEchoRTT: InputEchoRTT?) -> String {
        diagnosticLines(inputEchoRTT: inputEchoRTT).joined(separator: "\n")
    }

    func diagnosticLines(inputEchoRTT: InputEchoRTT?) -> [String] {
        ["控制端会话诊断"]
            + connectionFields(inputEchoRTT: inputEchoRTT).map { "\($0.label)：\($0.value)" }
            + ["控制端网络接口：\(localNetworkInterface?.label ?? "—")", "画面延迟"]
            + latencyFields.map { "\($0.label)：\($0.value)" }
            + ["主机画面"]
            + (hostVideo?.diagnosticLines ?? [
                "主机网络接口：—", "主机画面采样：—", "编码器：\(VideoEncoderAcceleration.unknown.label)",
            ])
    }

    private static func format(_ duration: Duration?) -> String {
        guard let duration else { return "—" }
        let (seconds, attoseconds) = duration.components
        return diagnosticValue(Double(seconds) * 1_000 + Double(attoseconds) / 1e15, unit: "ms")
    }
}
