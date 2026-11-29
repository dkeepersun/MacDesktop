import Foundation

package let videoDiagnosticsInterval = Duration.seconds(5)

public enum VideoNetworkInterface: String, Codable, Sendable {
    case wifi
    case ethernet

    package var label: String {
        switch self {
        case .wifi: "Wi-Fi"
        case .ethernet: "有线"
        }
    }
}

public enum VideoEncoderAcceleration: String, Codable, Sendable {
    case hardware
    case software
    case unknown

    package var label: String {
        switch self {
        case .hardware: "硬件"
        case .software: "软件"
        case .unknown: "未知"
        }
    }
}

/// How long the host spent on the reliable inputs it echoed during one diagnostics interval.
public struct HostInputTiming: Codable, Equatable, Sendable {
    public let echoes: Int
    /// From WebRTC delivering the input until the main thread starts executing it. Nil without a delivery time.
    public let queueMilliseconds: Double?
    public let injectMilliseconds: Double
    /// From the injection finishing until the input channel accepts the echo.
    public let echoMilliseconds: Double
    public let maximumMilliseconds: Double

    public init(
        echoes: Int, queueMilliseconds: Double?, injectMilliseconds: Double, echoMilliseconds: Double,
        maximumMilliseconds: Double
    ) {
        self.echoes = echoes
        self.queueMilliseconds = queueMilliseconds
        self.injectMilliseconds = injectMilliseconds
        self.echoMilliseconds = echoMilliseconds
        self.maximumMilliseconds = maximumMilliseconds
    }

    /// The host's average share of one echo round trip.
    public var averageMilliseconds: Double { (queueMilliseconds ?? 0) + injectMilliseconds + echoMilliseconds }

    var isValid: Bool {
        echoes > 0 && [queueMilliseconds, injectMilliseconds, echoMilliseconds, maximumMilliseconds].allSatisfy {
            $0.map { $0.isFinite && $0 >= 0 } ?? true
        }
    }

    package var diagnosticLine: String {
        "主机输入回显：\(echoes) 次，排队 \(diagnosticValue(queueMilliseconds, unit: "ms"))，"
            + "注入 \(diagnosticValue(injectMilliseconds, unit: "ms"))，"
            + "发送回显 \(diagnosticValue(echoMilliseconds, unit: "ms"))，"
            + "最长 \(diagnosticValue(maximumMilliseconds, unit: "ms"))"
    }
}

public struct HostVideoDiagnostics: Codable, Sendable {
    private enum Kind: String, Codable { case hostVideoDiagnostics }
    private var type = Kind.hostVideoDiagnostics
    package static let maxFrameBytes = 1_024
    public let captureFramesPerSecond: Double?
    public let idleFrames: UInt64
    public let sendFramesPerSecond: Double?
    public let encodeMilliseconds: Double?
    public let targetBitrateBitsPerSecond: Double?
    public let bitrateBitsPerSecond: Double?
    public let qualityLimitationReason: String?
    public let qualityLimitationDurationsSeconds: [String: Double]?
    public let encoderImplementation: String?
    public let encoderAcceleration: VideoEncoderAcceleration?
    public let powerEfficientEncoder: Bool?
    public let networkInterface: VideoNetworkInterface?
    public package(set) var inputTiming: HostInputTiming?
    /// Present while the controller asks the host to match its full screen (DKS-269).
    public package(set) var displayMatch: HostDisplayMatch?

    package init(
        captureFramesPerSecond: Double? = nil, idleFrames: UInt64 = 0,
        outbound: PeerStatistics.OutboundVideo? = nil, sendFramesPerSecond: Double? = nil,
        bitrateBitsPerSecond: Double? = nil,
        networkInterface: VideoNetworkInterface? = nil, encoderAcceleration: VideoEncoderAcceleration? = nil
    ) {
        self.captureFramesPerSecond = captureFramesPerSecond
        self.idleFrames = idleFrames
        self.sendFramesPerSecond = sendFramesPerSecond ?? outbound?.framesPerSecond
        encodeMilliseconds = averageMilliseconds(outbound?.totalEncodeTime, count: outbound?.framesEncoded)
        targetBitrateBitsPerSecond = outbound?.targetBitrate
        self.bitrateBitsPerSecond = bitrateBitsPerSecond
        qualityLimitationReason = outbound?.qualityLimitationReason
        qualityLimitationDurationsSeconds = outbound?.qualityLimitationDurations
        encoderImplementation = outbound?.encoderImplementation
        self.encoderAcceleration = encoderAcceleration
        powerEfficientEncoder = outbound?.powerEfficientEncoder
        self.networkInterface = networkInterface
    }

    package var diagnosticLines: [String] {
        let durations = qualityLimitationDurationsSeconds
        let durationText = durations?.keys.sorted().map { key in
            "\(key) \(diagnosticValue(durations?[key], unit: "s"))"
        }.joined(separator: "，")
        return [
            "主机网络接口：\(networkInterface?.label ?? "—")",
            "采集帧率：\(diagnosticValue(captureFramesPerSecond, unit: "fps"))",
            "静止跳过帧：\(idleFrames)",
            "发送帧率：\(diagnosticValue(sendFramesPerSecond, unit: "fps"))",
            "平均编码耗时：\(diagnosticValue(encodeMilliseconds, unit: "ms"))",
            "目标码率：\(diagnosticValue(targetBitrateBitsPerSecond.map { $0 / 1_000_000 }, unit: "Mb/s"))",
            "实际发送码率：\(diagnosticValue(bitrateBitsPerSecond.map { $0 / 1_000_000 }, unit: "Mb/s"))",
            "质量限制原因：\(qualityLimitationReason ?? "—")",
            "质量限制累计时间：\(durationText.flatMap { $0.isEmpty ? nil : $0 } ?? "—")",
            "编码器：\((encoderAcceleration ?? .unknown).label)",
            "编码器实现：\(encoderImplementation ?? "—")",
            "编码器能效标志：\(powerEfficientEncoder.map { $0 ? "是" : "否" } ?? "—")",
        ] + (inputTiming.map { [$0.diagnosticLine] } ?? [])
            + (displayMatch.map { ["主机分辨率匹配：\($0.label)"] } ?? [])
    }

    var isValid: Bool {
        let numbers = [
            captureFramesPerSecond, sendFramesPerSecond, encodeMilliseconds,
            targetBitrateBitsPerSecond, bitrateBitsPerSecond,
        ].compactMap { $0 }
        let durations = qualityLimitationDurationsSeconds ?? [:]
        let strings = [encoderImplementation, qualityLimitationReason].compactMap { $0 } + durations.keys
        return (numbers + durations.values).allSatisfy { $0.isFinite && $0 >= 0 }
            && inputTiming?.isValid != false
            && strings.allSatisfy { !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }
    }
}

package func averageMilliseconds(_ seconds: Double?, count: Double?) -> Double? {
    guard let seconds, seconds.isFinite, seconds >= 0,
          let count, count.isFinite, count > 0 else { return nil }
    let average = seconds / count * 1_000
    return average.isFinite ? average : nil
}

package extension Duration {
    var inMilliseconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    }
}

package func diagnosticValue(_ number: Double?, unit: String = "") -> String {
    guard let number, number.isFinite else { return "—" }
    let value = number.formatted(.number.precision(.fractionLength(0...2)).grouping(.never))
    return unit.isEmpty ? value : "\(value) \(unit)"
}
