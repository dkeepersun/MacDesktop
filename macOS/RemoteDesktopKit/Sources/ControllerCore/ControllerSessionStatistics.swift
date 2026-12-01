import Foundation
import RemoteCore

/// How often the controller reports its session's quality to the Go service (DKS-512).
let sessionStatsInterval = Duration.seconds(10)

public struct ControllerSessionStatistics: Sendable {
    private enum Output {
        case overlay, diagnostics

        var millisecondsUnit: String { self == .overlay ? "毫秒" : "ms" }
    }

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
    private let jitterBufferTargetMilliseconds: Double?
    private let candidateTypes: (local: ICECandidateType?, remote: ICECandidateType?)
    private let frameDimensions: (width: Int, height: Int)?
    private let frameSize: String?
    private let recovery: PeerStatistics.VideoRecovery?
    private let framesDropped: Double?
    private let stalls: VideoStalls?
    private let decoderImplementation: String?
    private let decodedVideoQuality: PeerStatistics.DecodedVideoQuality?
    private let hostVideo: HostVideoDiagnostics?
    private let localNetworkInterface: VideoNetworkInterface?

    init(
        report: PeerStatistics, previousVideo: PeerStatistics.InboundVideo?,
        hostVideo: HostVideoDiagnostics?, renderIntervalSeconds: Double?
    ) {
        let pair = report.selectedCandidatePair
        roundTripTimeMilliseconds = pair?.roundTripTimeSeconds.map { $0 * 1_000 }
        path = pair?.path
        candidateTypes = (pair?.localType, pair?.remoteType)
        localNetworkInterface = pair?.localNetworkInterface
        self.hostVideo = hostVideo
        decodedVideoQuality = report.decodedVideoQuality

        let video = report.inboundVideo
        jitterBufferMilliseconds = averageMilliseconds(video?.jitterBufferDelay, count: video?.jitterBufferEmittedCount)
        jitterBufferTargetMilliseconds = averageMilliseconds(video?.jitterBufferTargetDelay,
                                                               count: video?.jitterBufferEmittedCount)
        recovery = video?.recovery
        if let width = video?.frameWidth, let height = video?.frameHeight, width > 0, height > 0 {
            frameSize = "\(diagnosticValue(width)) × \(diagnosticValue(height))"
            if let width = Int(exactly: width.rounded()), let height = Int(exactly: height.rounded()) {
                frameDimensions = (width, height)
            } else {
                frameDimensions = nil
            }
        } else {
            frameSize = nil
            frameDimensions = nil
        }
        decodeMilliseconds = averageMilliseconds(video?.totalDecodeTime, count: video?.framesDecoded)
        processingMilliseconds = averageMilliseconds(video?.totalProcessingDelay, count: video?.framesDecoded)
        framesDropped = video?.framesDropped
        stalls = video?.stalls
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
        if let first = Self.mediaPacketsReceived(previousVideo), let last = Self.mediaPacketsReceived(video),
           last >= first, let lost = change(\.packetsLost) {
            // Late or duplicate packets can reduce WebRTC's cumulative loss estimate.
            let lost = max(0, lost)
            let total = (last - first) + lost
            packetLoss = total > 0 ? lost / total : nil
        } else {
            packetLoss = nil
        }
    }

    private static func mediaPacketsReceived(_ video: PeerStatistics.InboundVideo) -> Double? {
        guard let received = video.packetsReceived else { return nil }
        // Video packetsLost measures the primary stream, while packetsReceived also includes repair traffic.
        let media = received - (video.recovery.retransmittedPackets ?? 0) - (video.recovery.fecPacketsReceived ?? 0)
        return media >= 0 ? media : nil
    }

    public func connectionFields(inputEchoRTT: InputEchoRTT?) -> [(label: String, value: String)] {
        connectionFields(inputEchoRTT: inputEchoRTT, for: .overlay)
    }

    /// What the statistics overlay shows until 「显示全部」 (DKS-545), in this order: the quality of the connection at a
    /// glance, as the admin console's 延迟, 帧率, 码率, 丢包 and 路径 columns show it (without 分辨率).
    static let summaryLabels = ["网络往返延迟", "帧率", "码率", "丢包", "连接路径"]

    public var summaryFields: [(label: String, value: String)] {
        let fields = connectionFields(inputEchoRTT: nil, for: .overlay)
        return Self.summaryLabels.compactMap { label in fields.first { $0.label == label } }
    }

    /// The connection fields 「显示全部」 adds below the summary.
    public func otherConnectionFields(inputEchoRTT: InputEchoRTT?) -> [(label: String, value: String)] {
        connectionFields(inputEchoRTT: inputEchoRTT, for: .overlay).filter { !Self.summaryLabels.contains($0.label) }
    }

    /// The overlay's connection fields as the controller reports them for the admin console (DKS-512), rounded to the
    /// two decimals the overlay shows.
    func sessionStats(sessionID: String, inputEchoRTT: InputEchoRTT?) -> SessionStats {
        func rounded(_ value: Double?) -> Double? {
            value.flatMap { $0.isFinite ? ($0 * 100).rounded() / 100 : nil }
        }
        let relayed = path == .relay
        return SessionStats(
            sessionID: sessionID,
            path: path.map { $0 == .relay ? .relay : .direct },
            localCandidateType: relayed ? candidateTypes.local : nil,
            remoteCandidateType: relayed ? candidateTypes.remote : nil,
            rttMs: rounded(roundTripTimeMilliseconds),
            bitrateKbps: rounded(bitrateBitsPerSecond.map { $0 / 1_000 }),
            fps: rounded(framesPerSecond),
            packetLossPercent: rounded(packetLoss.map { $0 * 100 }),
            width: frameDimensions?.width, height: frameDimensions?.height,
            inputEchoMs: rounded(inputEchoRTT?.average.inMilliseconds)
        )
    }

    private func connectionFields(
        inputEchoRTT: InputEchoRTT?, for output: Output
    ) -> [(label: String, value: String)] {
        let pathLabel: String = switch path {
        case .direct: "直连"
        case .relay: "中继"
        case nil: "—"
        }
        let localized = output == .overlay
        let milliseconds = output.millisecondsUnit
        return [
            ("帧率", diagnosticValue(framesPerSecond, unit: localized ? "帧/秒" : "fps")),
            ("分辨率", frameSize ?? "—"),
            ("码率", diagnosticValue(bitrateBitsPerSecond.map { $0 / 1_000_000 }, unit: localized ? "兆比特/秒" : "Mb/s")),
            ("丢包", packetLoss?.formatted(.percent.precision(.fractionLength(1))) ?? "—"),
            (localized ? "网络往返延迟" : "WebRTC RTT", diagnosticValue(roundTripTimeMilliseconds, unit: milliseconds)),
            ("连接路径", pathLabel),
            ("输入回显平均", Self.format(inputEchoRTT?.average, unit: milliseconds)),
            ("输入回显最大", Self.format(inputEchoRTT?.maximum, unit: milliseconds)),
        ] + (hostVideo?.displayMatch.map { [("主机分辨率匹配", $0.label)] } ?? [])
            + echoSegmentFields(inputEchoRTT, unit: milliseconds)
    }

    /// Splits the average echo round trip into the parts each side measured. The rest is the network and the channel.
    /// The host reports its last 5-second interval, so the remainder is an estimate.
    private func echoSegmentFields(_ rtt: InputEchoRTT?, unit: String) -> [(label: String, value: String)] {
        let host = hostVideo?.inputTiming
        let controllerQueue = rtt?.queueAverage?.inMilliseconds
        var network: Double?
        if let rtt, let host {
            network = max(0, rtt.average.inMilliseconds - rtt.sendAverage.inMilliseconds
                - (controllerQueue ?? 0) - host.averageMilliseconds)
        }
        return [
            ("回显·控制端发送", Self.format(rtt?.sendAverage, unit: unit)),
            ("回显·网络往返", diagnosticValue(network, unit: unit)),
            ("回显·主机排队", diagnosticValue(host?.queueMilliseconds, unit: unit)),
            ("回显·主机注入", diagnosticValue(host?.injectMilliseconds, unit: unit)),
            ("回显·主机发送回显", diagnosticValue(host?.echoMilliseconds, unit: unit)),
            ("回显·控制端排队", diagnosticValue(controllerQueue, unit: unit)),
        ]
    }

    public var videoLatencyFields: [(label: String, value: String)] {
        latencyFields(for: .overlay) + [("编码器", (hostVideo?.encoderAcceleration ?? .unknown).label)]
    }

    private func latencyFields(for output: Output) -> [(label: String, value: String)] {
        let milliseconds = output.millisecondsUnit
        var clarity = Self.format(decodedVideoQuality?.clarityDuration, unit: milliseconds)
        if let quality = decodedVideoQuality, quality.clarityDuration != nil, quality.isClarityDurationEstimated {
            clarity += "（估算）"
        }
        return [
            ("估算单程延迟", diagnosticValue(estimatedLatencyMilliseconds, unit: milliseconds)),
            ("主机编码", diagnosticValue(hostVideo?.encodeMilliseconds, unit: milliseconds)),
            ("网络单程估算", diagnosticValue(roundTripTimeMilliseconds.map { $0 / 2 }, unit: milliseconds)),
            ("抖动缓冲", diagnosticValue(jitterBufferMilliseconds, unit: milliseconds)),
            ("抖动缓冲目标", diagnosticValue(jitterBufferTargetMilliseconds, unit: milliseconds)),
            ("解码", diagnosticValue(decodeMilliseconds, unit: milliseconds)),
            ("解码帧 QP", diagnosticValue(decodedVideoQuality.map { Double($0.qp) })),
            ("画面清晰用时", clarity),
            ("处理", diagnosticValue(processingMilliseconds, unit: milliseconds)),
            ("渲染一帧估算", diagnosticValue(renderIntervalMilliseconds, unit: milliseconds)),
            ("累计丢帧", diagnosticValue(framesDropped)),
            ("卡顿次数", diagnosticValue(stalls.map { Double($0.count) })),
            ("卡顿总时长", diagnosticValue(stalls.map { $0.duration.inMilliseconds / 1_000 },
                                       unit: output == .overlay ? "秒" : "s")),
            ("NACK", diagnosticValue(recovery?.nackCount)),
            ("RTX 重传包", diagnosticValue(recovery?.retransmittedPackets)),
            ("FEC 冗余包", diagnosticValue(recovery?.fecPacketsReceived)),
            ("FEC 丢弃包", diagnosticValue(recovery?.fecPacketsDiscarded)),
            ("FEC 恢复包", recovery?.observedFECRecoveries.map { "≥\($0)" } ?? "—"),
            ("PLI", diagnosticValue(recovery?.pliCount)),
            ("FIR", diagnosticValue(recovery?.firCount)),
            ("解码器", decoderImplementation ?? "—"),
        ]
    }

    public func diagnosticsText(inputEchoRTT: InputEchoRTT?) -> String {
        diagnosticLines(inputEchoRTT: inputEchoRTT).joined(separator: "\n")
    }

    func diagnosticLines(inputEchoRTT: InputEchoRTT?) -> [String] {
        ["控制端会话诊断"]
            + connectionFields(inputEchoRTT: inputEchoRTT, for: .diagnostics).map { "\($0.label)：\($0.value)" }
            + ["控制端网络接口：\(localNetworkInterface?.label ?? "—")", "画面延迟"]
            + latencyFields(for: .diagnostics).map { "\($0.label)：\($0.value)" }
            + ["主机画面"]
            + (hostVideo?.diagnosticLines ?? [
                "主机网络接口：—", "主机画面采样：—", "编码器：\(VideoEncoderAcceleration.unknown.label)",
            ])
    }

    private static func format(_ duration: Duration?, unit: String) -> String {
        diagnosticValue(duration?.inMilliseconds, unit: unit)
    }
}
