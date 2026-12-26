import CoreVideo
import Foundation
import Network
import OSLog
import Synchronization
@preconcurrency import WebRTC

@MainActor public final class WebRTCSessionFactory {
    private static let initializeFieldTrials: Void = {
        RTCInitFieldTrialDictionary([
            kRTCFieldTrialFlexFec03AdvertisedKey: kRTCFieldTrialEnabledValue,
            kRTCFieldTrialFlexFec03Key: kRTCFieldTrialEnabledValue,
            // The ICE socket also carries SCTP, which has no DSCP setting in the ObjC API.
            "WebRTC-DscpFieldTrial": "override_dscp:34", // AF41
            "WebRTC-ForceSendPlayoutDelay": "min_ms:0,max_ms:100",
            // libwebrtc's built-in screenshare setting paces at 1.0x the bandwidth estimate, so after an idle period
            // a page of sharp text (about 300 KB) needs about 0.4 s to leave the host. The pacer's general 2.5x
            // default cuts that to about 0.15 s. The other fields keep the built-in values:
            // max paced queue ms, ALR usage %, ALR start and stop budget %, group.
            "WebRTC-ProbingScreenshareBwe": "2.5,2875,80,40,-60,3",
        ])
    }()
    private let factory: RTCPeerConnectionFactory?
    private let video: WebRTCVideo?
    private let monitorEncoder: Bool
    /// Asked as each peer is made: true limits ICE to relayed candidates (`iceTransportPolicy = .relay`), for testing
    /// the TURN relay (the controller's `ForceTURNRelay`, DKS-595).
    private let relayOnly: @MainActor () -> Bool

    package static func initializeWebRTC() {
        _ = initializeFieldTrials
    }

    public convenience init(video: WebRTCVideo? = nil, relayOnly: @escaping @MainActor () -> Bool = { false }) {
        Self.initializeWebRTC()
        self.init(factory: nil, video: video, relayOnly: relayOnly)
    }

    package init(factory: RTCPeerConnectionFactory?, video: WebRTCVideo? = nil, monitorEncoder: Bool = false,
                 relayOnly: @escaping @MainActor () -> Bool = { false }) {
        self.factory = factory
        self.video = video
        self.monitorEncoder = monitorEncoder
        self.relayOnly = relayOnly
    }

    /// The ICE transport policy a peer this factory made runs with, as its peer connection reports it.
    package static func iceTransportPolicy(of peer: any ControllerSessionPeer) -> RTCIceTransportPolicy? {
        (peer as? WebRTCPeer)?.iceTransportPolicy
    }

    public static func monitoringHostEncoder() -> WebRTCSessionFactory {
        initializeWebRTC()
        _ = VideoEncoderLog.callbackLogger
        return WebRTCSessionFactory(factory: nil, monitorEncoder: true)
    }

    public func makePeer(iceServers: [ICEServer], codec: VideoCodec) throws -> any HostSessionPeer & ControllerSessionPeer {
        let encoderLog = monitorEncoder ? VideoEncoderLog() : nil
        let decodedQuality = H264VideoQuality()
        let refinementReceipts = VideoRefinementReceipts()
        let factory = self.factory ?? RTCPeerConnectionFactory(
            encoderFactory: SharedDisplayEncoderFactory(encoderLog: encoderLog, refinementReceipts: refinementReceipts),
            decoderFactory: SharedDisplayDecoderFactory(quality: decodedQuality)
        )
        switch codec {
        case .h264:
            return try WebRTCPeer(factory: factory, iceServers: iceServers, relayOnly: relayOnly(), video: video,
                                  encoderLog: encoderLog, decodedQuality: decodedQuality,
                                  refinementReceipts: self.factory == nil ? refinementReceipts : nil)
        }
    }
}

// Level 4.2 accommodates the shared display's 1920×1080 at 60 frames/s.
private func sharedDisplayCodecs() -> [RTCVideoCodecInfo] {
    ["640c2a", "42e02a"].map { profileLevel in
        RTCVideoCodecInfo(name: "H264", parameters: [
            "profile-level-id": profileLevel,
            "level-asymmetry-allowed": "1",
            "packetization-mode": "1",
        ])
    }
}

private final class SharedDisplayEncoderFactory: RTCVideoEncoderFactoryH264 {
    private let encoderLog: VideoEncoderLog?
    private let refinementReceipts: VideoRefinementReceipts

    init(encoderLog: VideoEncoderLog?, refinementReceipts: VideoRefinementReceipts) {
        self.encoderLog = encoderLog
        self.refinementReceipts = refinementReceipts
        super.init()
    }

    override func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? {
        ObservedH264Encoder(codecInfo: info, log: encoderLog, refinementReceipts: refinementReceipts)
    }

    override func supportedCodecs() -> [RTCVideoCodecInfo] { sharedDisplayCodecs() }
}

private final class SharedDisplayDecoderFactory: RTCVideoDecoderFactoryH264 {
    private let quality: H264VideoQuality

    init(quality: H264VideoQuality) {
        self.quality = quality
        super.init()
    }

    override func supportedCodecs() -> [RTCVideoCodecInfo] { sharedDisplayCodecs() }
    override func createDecoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoDecoder)? {
        ObservedH264Decoder(quality: quality)
    }
}

enum WebRTCError: Error {
    case peerCreationFailed
    case trackCreationFailed
    case channelCreationFailed
    case invalidCandidate
}

@MainActor package final class ICEPathMonitor {
    package var onPathChange: PeerPathHandler?
    private var path = PeerPath.connecting
    private var revision: UInt64 = 0
    private var closed = false

    package init() {}

    package func report(_ path: PeerPath) async {
        guard !closed else { return }
        revision &+= 1
        self.path = path
        await onPathChange?(path)
    }

    package func refreshAfterDisconnection(
        readSelectedPair: () async -> PeerStatistics.CandidatePair?
    ) async {
        guard !closed, !Task.isCancelled, path == .direct || path == .relay else { return }
        let previousRevision = revision
        let pair = await readSelectedPair()
        guard !closed, !Task.isCancelled, revision == previousRevision, pair == nil else { return }
        await report(.connecting)
    }

    package func refreshAfterRemoteRelayCandidate(
        readSelectedPair: () async -> PeerStatistics.CandidatePair?
    ) async {
        while !closed, !Task.isCancelled {
            switch path {
            case .failed, .iceFailed, .networkPathChanged: return
            case .direct, .relay, .connecting: break
            }
            let previousRevision = revision
            let pair = await readSelectedPair()
            guard !closed, !Task.isCancelled else { return }
            if revision != previousRevision { continue }
            if pair?.path == .relay, path != .relay { await report(.relay) }
            return
        }
    }

    package func close() {
        closed = true
        onPathChange = nil
    }
}

@MainActor private final class WebRTCPeer: NSObject, HostSessionPeer, ControllerSessionPeer, TransferChannel,
    RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private static let movementBufferLimit: UInt64 = 1024

    private let pathMonitor = ICEPathMonitor()
    private let iceLogger = Logger(subsystem: "com.dkeepersun.macdesktop", category: "ICE")
    private var lastICEState: RTCIceConnectionState?
    private var networkMonitor: NWPathMonitor?
    private var networkInterface: NWInterface?
    var onICEConnectivityChange: ((ICEConnectivityChange) -> Void)?
    private var iceDisconnectionCheck: Task<Void, Never>?
    private var remoteRelayCheck: Task<Void, Never>?
    var onPathChange: PeerPathHandler? {
        get { pathMonitor.onPathChange }
        set { pathMonitor.onPathChange = newValue }
    }
    let localCandidates: AsyncStream<ICECandidate>
    private let candidateOutput: AsyncStream<ICECandidate>.Continuation
    private let candidateInterfaces = Mutex(LocalICECandidates())
    private let factory: RTCPeerConnectionFactory
    private let connection: RTCPeerConnection
    private let video: WebRTCVideo?
    private let encoderLog: VideoEncoderLog?
    private let recoveryLog: FlexFECRecoveryLog?
    private let decodedQuality: H264VideoQuality
    private let refinementReceipts: VideoRefinementReceipts?
    private var sharedDisplaySender: SharedDisplaySender?
    private let videoTransport = VideoTransport()
    private var videoBitrateFloorTask: Task<Void, Never>?
    var encoderAcceleration: VideoEncoderAcceleration { encoderLog?.acceleration ?? .unknown }
    private var inputChannel: RTCDataChannel?
    private var pointerChannel: RTCDataChannel?
    private var rtcTransferChannel: RTCDataChannel?
    private var videoRefinementChannel: RTCDataChannel?
    private var sendRefinementReceipts: Task<Void, Never>?
    var transferChannel: (any TransferChannel)? { self }
    var onTransfer: ((TransferChannelEvent) -> Void)?
    private var receiver = InputChannelReceiver()
    var onCursor: ((CursorShape) -> Void)?
    var onInput: ((InputChannelEvent) -> Void)?
    var onPointer: ((InputChannelEvent) -> Void)?
    private var closed = false

    init(factory: RTCPeerConnectionFactory, iceServers: [ICEServer], relayOnly: Bool, video: WebRTCVideo?,
         encoderLog: VideoEncoderLog?, decodedQuality: H264VideoQuality,
         refinementReceipts: VideoRefinementReceipts?) throws {
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.enableDscp = true
        configuration.iceServers = iceServers.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }
        configuration.iceTransportPolicy = relayOnly ? .relay : .all

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let connection = factory.peerConnection(with: configuration, constraints: constraints, delegate: nil)
        else { throw WebRTCError.peerCreationFailed }

        self.connection = connection
        self.factory = factory
        self.video = video
        self.encoderLog = encoderLog
        self.decodedQuality = decodedQuality
        self.refinementReceipts = refinementReceipts
        self.recoveryLog = video == nil ? nil : FlexFECRecoveryLog()
        (localCandidates, candidateOutput) = AsyncStream.makeStream()
        super.init()
        connection.delegate = self
        if relayOnly { iceLogger.notice("ICE uses relayed candidates only (ForceTURNRelay)") }
    }

    var iceTransportPolicy: RTCIceTransportPolicy { connection.configuration.iceTransportPolicy }

    func addSharedDisplayTrack(configuration: SharedDisplayVideoConfiguration) throws -> any SharedDisplayVideoSink {
        let source = factory.videoSource(forScreenCast: true)
        let track = factory.videoTrack(with: source, trackId: "shared-display")
        guard let sender = connection.add(track, streamIds: ["shared-display"])
        else { throw WebRTCError.trackCreationFailed }

        sharedDisplaySender = try SharedDisplaySender(sender: sender, configuration: configuration)
        return WebRTCSharedDisplayTrack(source: source, transport: videoTransport, refinementReceipts: refinementReceipts)
    }

    func createDataChannel(label: String) throws {
        guard let kind = SessionDataChannelLabel(rawValue: label) else {
            throw WebRTCError.channelCreationFailed
        }
        let configuration = RTCDataChannelConfiguration()
        configuration.isOrdered = kind != .pointer && kind != .videoRefinement
        if kind == .pointer { configuration.maxRetransmits = 0 }
        guard let channel = connection.dataChannel(forLabel: label, configuration: configuration)
        else { throw WebRTCError.channelCreationFailed }
        switch kind {
        case .input: inputChannel = channel
        case .pointer: pointerChannel = channel
        case .transfer: rtcTransferChannel = channel
        case .videoRefinement: videoRefinementChannel = channel
        }
        channel.delegate = self
    }

    private func openRefinementFeedback() {
        guard refinementReceipts != nil, videoRefinementChannel == nil, sharedDisplaySender == nil else { return }
        // The controller opens this channel; until it is open, the host sends no delivery retries.
        try? createDataChannel(label: SessionDataChannelLabel.videoRefinement.rawValue)
        guard let channel = videoRefinementChannel else { return }
        sendRefinementReceipts = Task { [receipts = decodedQuality.refinementReceipts.stream] in
            for await id in receipts {
                guard !Task.isCancelled else { return }
                guard channel.readyState == .open else { continue }
                let data = withUnsafeBytes(of: id.bigEndian) { Data($0) }
                _ = channel.sendData(RTCDataBuffer(data: data, isBinary: true))
            }
        }
    }

    var bufferedAmount: UInt64? {
        guard let rtcTransferChannel, rtcTransferChannel.readyState == .open else { return nil }
        return rtcTransferChannel.bufferedAmount
    }

    func sendTransfer(_ data: Data, isBinary: Bool) -> Bool {
        guard let rtcTransferChannel, rtcTransferChannel.readyState == .open else { return false }
        return rtcTransferChannel.sendData(RTCDataBuffer(data: data, isBinary: isBinary))
    }

    func sendInput(_ message: InputMessage) -> Bool {
        guard let inputChannel, inputChannel.readyState == .open,
              let data = try? JSONEncoder().encode(message) else { return false }
        return inputChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    var hasInputBufferCapacity: Bool {
        guard let inputChannel, inputChannel.readyState == .open else { return false }
        return inputChannel.bufferedAmount <= Self.movementBufferLimit
    }

    var isPointerChannelOpen: Bool { pointerChannel?.readyState == .open }

    func sendPointer(_ message: InputMessage) -> Bool {
        guard case .move = message.action, message.modifierFlags != nil,
              let pointerChannel, pointerChannel.readyState == .open,
              pointerChannel.bufferedAmount <= Self.movementBufferLimit,
              let data = try? JSONEncoder().encode(message) else { return false }
        return pointerChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func sendVideoDiagnostics(_ sample: HostVideoDiagnostics) -> Bool {
        guard let inputChannel, inputChannel.readyState == .open, inputChannel.bufferedAmount == 0,
              let data = try? JSONEncoder().encode(sample), data.count <= HostVideoDiagnostics.maxFrameBytes else { return false }
        return inputChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func sendCaptureStatus(_ status: HostCaptureStatus) -> Bool {
        guard let inputChannel, inputChannel.readyState == .open,
              let data = try? JSONEncoder().encode(status) else { return false }
        return inputChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func sendInputAvailability(accessibilityGranted: Bool) -> Bool {
        guard hasInputBufferCapacity, let inputChannel,
              let data = try? JSONEncoder().encode(HostInputAvailability(accessibilityGranted: accessibilityGranted))
        else { return false }
        return inputChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func sendSessionVideo(_ request: SessionVideoRequest) -> Bool {
        guard let inputChannel, inputChannel.readyState == .open,
              let data = try? JSONEncoder().encode(request) else { return false }
        return inputChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func sendSessionEnd() -> Bool { send(SessionEndNotice()) }

    func sendSessionEnd(reason: DisconnectReason) -> Bool { send(SessionEndNotice(reason: reason)) }

    private func send(_ notice: SessionEndNotice) -> Bool {
        guard let inputChannel, inputChannel.readyState == .open,
              let data = try? JSONEncoder().encode(notice) else { return false }
        return inputChannel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func applySessionVideo(_ request: SessionVideoRequest) {
        sharedDisplaySender?.apply(request)
    }

    func readStatistics() async -> PeerStatistics {
        var reports = statisticsResponse().stream.makeAsyncIterator()
        return await reports.next() ?? PeerStatistics()
    }

    private func statisticsResponse() -> (
        stream: AsyncStream<PeerStatistics>, continuation: AsyncStream<PeerStatistics>.Continuation
    ) {
        let response = AsyncStream.makeStream(of: PeerStatistics.self, bufferingPolicy: .bufferingNewest(1))
        connection.statistics { @Sendable [weak self, recoveryLog, encoderLog, decodedQuality, stalls = video?.stalls] report in
            let candidates = self?.candidateInterfaces.withLock { $0 } ?? LocalICECandidates()
            var statistics = Self.statistics(
                from: report, localCandidates: candidates, recoveryLog: recoveryLog,
                largestKeyFrameBytes: encoderLog?.largestKeyFrameBytes, decodedQuality: decodedQuality.snapshot
            )
            if let stalls, let video = statistics.inboundVideo {
                statistics.inboundVideo?.stalls = stalls.read(packetsLost: video.packetsLost)
            }
            response.continuation.yield(statistics)
            response.continuation.finish()
        }
        return response
    }

    private func readFreshSelectedPair() async -> PeerStatistics.CandidatePair? {
        guard !closed, !Task.isCancelled else { return nil }
        // A report started before the ICE change may still be in flight.
        // Let it finish and expire from WebRTC's 50 ms statistics cache.
        _ = await readStatistics()
        do { try await Task.sleep(for: .milliseconds(50)) }
        catch { return nil }
        guard !closed, !Task.isCancelled else { return nil }
        return await readStatistics().selectedCandidatePair
    }

    private nonisolated static func statistics(
        from report: RTCStatisticsReport, localCandidates: LocalICECandidates,
        recoveryLog: FlexFECRecoveryLog?, largestKeyFrameBytes: Int?, decodedQuality: PeerStatistics.DecodedVideoQuality?
    ) -> PeerStatistics {
        let records = report.statistics
        let inbound = records.values.first {
            $0.type == "inbound-rtp" && $0.values["kind"] as? String == "video"
        }
        let video = inbound.map { video in
            let recovered: Int?
            if let ssrc = video.values["ssrc"] as? NSNumber, let fec = video.values["fecSsrc"] as? NSNumber {
                recovered = recoveryLog?.count(media: ssrc.uint32Value, fec: fec.uint32Value)
            } else {
                recovered = nil
            }
            return PeerStatistics.InboundVideo(
                id: video.id, timestampSeconds: video.timestamp_us / 1_000_000,
                framesPerSecond: video.number("framesPerSecond"), framesDecoded: video.number("framesDecoded"),
                bytesReceived: video.number("bytesReceived"), packetsReceived: video.number("packetsReceived"),
                packetsLost: video.number("packetsLost"),
                jitterBufferDelay: video.number("jitterBufferDelay"),
                jitterBufferEmittedCount: video.number("jitterBufferEmittedCount"),
                totalDecodeTime: video.number("totalDecodeTime"), totalProcessingDelay: video.number("totalProcessingDelay"),
                framesDropped: video.number("framesDropped"),
                decoderImplementation: video.values["decoderImplementation"] as? String,
                jitterBufferTargetDelay: video.number("jitterBufferTargetDelay"),
                frameWidth: video.number("frameWidth"), frameHeight: video.number("frameHeight"),
                recovery: .init(
                    nackCount: video.number("nackCount"), pliCount: video.number("pliCount"), firCount: video.number("firCount"),
                    retransmittedPackets: video.number("retransmittedPacketsReceived"),
                    fecPacketsReceived: video.number("fecPacketsReceived"),
                    fecPacketsDiscarded: video.number("fecPacketsDiscarded"), observedFECRecoveries: recovered
                )
            )
        }
        let outbound = records.values.first {
            $0.type == "outbound-rtp" && $0.values["kind"] as? String == "video"
        }
        let sentVideo = outbound.map { video in
            PeerStatistics.OutboundVideo(
                id: video.id, timestampSeconds: video.timestamp_us / 1_000_000,
                framesPerSecond: video.number("framesPerSecond"),
                framesSent: video.number("framesSent"),
                framesEncoded: video.number("framesEncoded"), totalEncodeTime: video.number("totalEncodeTime"),
                bytesSent: video.number("bytesSent"), targetBitrate: video.number("targetBitrate"),
                qualityLimitationReason: video.values["qualityLimitationReason"] as? String,
                qualityLimitationDurations: (video.values["qualityLimitationDurations"] as? [String: NSNumber])?
                    .mapValues(\.doubleValue),
                encoderImplementation: video.values["encoderImplementation"] as? String,
                powerEfficientEncoder: video.values["powerEfficientEncoder"] as? Bool,
                largestKeyFrameBytes: largestKeyFrameBytes
            )
        }

        let pairID: String?
        if let transportID = (inbound ?? outbound)?.values["transportId"] as? String {
            pairID = records[transportID]?.values["selectedCandidatePairId"] as? String
        } else {
            let selected = records.values.compactMap { record in
                record.type == "transport" ? record.values["selectedCandidatePairId"] as? String : nil
            }
            pairID = selected.count == 1 ? selected.first : nil
        }
        let pair = pairID.flatMap { records[$0] }.map { pair in
            func candidate(_ key: String) -> RTCStatistics? {
                (pair.values[key] as? String).flatMap { records[$0] }
            }
            let local = candidate("localCandidateId")
            return PeerStatistics.CandidatePair(
                local: local?.values, remote: candidate("remoteCandidateId")?.values,
                roundTripTimeSeconds: pair.number("currentRoundTripTime"),
                localNetworkInterface: local.flatMap {
                    localCandidates.networkInterface(for: $0.values, matchingAddress: VideoNetworkInterface.matching)
                },
                bytesSent: pair.number("bytesSent")
            )
        }
        return PeerStatistics(inboundVideo: video, outboundVideo: sentVideo, selectedCandidatePair: pair,
                              decodedVideoQuality: decodedQuality)
    }

    nonisolated func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data
        let isBinary = buffer.isBinary
        let receivedAt = ContinuousClock.now
        DispatchQueue.main.async { [weak self] in
            guard let self, !closed else { return }
            if rtcTransferChannel === channel {
                onTransfer?(.message(data, isBinary: isBinary))
                return
            }
            if videoRefinementChannel === channel {
                guard isBinary, data.count == MemoryLayout<UInt32>.size else { return }
                let id = data.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                refinementReceipts?.acknowledge(id)
                return
            }
            guard !isBinary else { return }
            if pointerChannel === channel {
                if let message = try? JSONDecoder().decode(InputMessage.self, from: data),
                   case .move = message.action {
                    onPointer?(.message(message))
                }
                return
            }
            guard inputChannel === channel else { return }
            switch receiver.receive(data) {
            case .input(var message):
                message.receivedAt = receivedAt
                onInput?(.message(message))
            case .cursor(let shape): onCursor?(shape)
            case .hostVideoDiagnostics(let sample): onInput?(.hostVideoDiagnostics(sample))
            case .sessionVideo(let request): onInput?(.sessionVideo(request))
            case .hostCaptureStatus(let status): onInput?(.hostCaptureStatus(status))
            case .hostInputAvailability(let availability):
                onInput?(.hostInputAvailability(accessibilityGranted: availability.accessibilityGranted))
            case .sessionEnd(let notice): onInput?(.sessionEnded(notice.reason))
            case nil: break
            }
        }
    }

    nonisolated func dataChannelDidChangeState(_ channel: RTCDataChannel) {
        let state = channel.readyState
        let event: InputChannelEvent
        switch state {
        case .open: event = .opened
        case .closing, .closed: event = .closed
        default: return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !closed else { return }
            if pointerChannel === channel {
                onPointer?(event)
                return
            }
            if videoRefinementChannel === channel {
                if sharedDisplaySender != nil {
                    refinementReceipts?.setEnabled(state == .open)
                }
                return
            }
            guard state != .closing else { return }
            if rtcTransferChannel === channel {
                if case .opened = event { onTransfer?(.opened) }
                if case .closed = event { onTransfer?(.closed) }
                return
            }
            guard inputChannel === channel else { return }
            switch event {
            case .opened: startNetworkMonitor()
            case .closed: receiver = InputChannelReceiver()
            default: break
            }
            onInput?(event)
        }
    }

    private func startNetworkMonitor() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied,
                  let interface = path.availableInterfaces.first(where: { path.usesInterfaceType($0.type) }) else { return }
            Task { @MainActor [weak self] in
                guard let self, !closed else { return }
                let previous = networkInterface
                networkInterface = interface
                if let previous, previous != interface {
                    await pathMonitor.report(.networkPathChanged)
                }
            }
        }
        networkMonitor = monitor
        monitor.start(queue: .main)
    }

    func sendCursor(_ shape: CursorShape) async -> Bool {
        guard let channel = inputChannel, channel.readyState == .open else { return false }
        return await shape.send(bufferedAmount: { channel.readyState == .open ? channel.bufferedAmount : nil }) {
            channel.sendData(RTCDataBuffer(data: $0, isBinary: false))
        }
    }

    func makeOffer() async throws -> String {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let generatedOffer = try await connection.offer(for: constraints)
        let offer = sharedDisplaySender.map {
            RTCSessionDescription(type: .offer, sdp: $0.sdpWithStartBitrate(generatedOffer.sdp))
        } ?? generatedOffer
        try await connection.setLocalDescription(offer)
        return offer.sdp
    }

    func makeAnswer() async throws -> String {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let answer = try await connection.answer(for: constraints)
        try await connection.setLocalDescription(answer)
        return answer.sdp
    }

    func setRemoteDescription(_ sdp: String, type: SessionDescriptionType) async throws {
        // libwebrtc reads the sending codec's bitrate hint from the remote description.
        let sdp = type == .answer ? (sharedDisplaySender?.sdpWithStartBitrate(sdp) ?? sdp) : sdp
        try await connection.setRemoteDescription(RTCSessionDescription(type: type == .offer ? .offer : .answer, sdp: sdp))
        guard !closed else { return }
        if let video {
            let track = connection.receivers.lazy.compactMap { $0.track as? RTCVideoTrack }.first
            video.setTrack(track)
        }
        if sharedDisplaySender != nil, videoBitrateFloorTask == nil {
            videoBitrateFloorTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let report = await self?.readStatistics(), !Task.isCancelled else { return }
                    self?.sharedDisplaySender?.updateBitrateFloor(for: report.selectedCandidatePair)
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                }
            }
        }
    }

    func addRemoteCandidate(_ candidate: ICECandidate) async throws {
        guard let index = Int32(exactly: candidate.sdpMLineIndex ?? -1) else {
            throw WebRTCError.invalidCandidate
        }
        let rtcCandidate = RTCIceCandidate(sdp: candidate.candidate, sdpMLineIndex: index, sdpMid: candidate.sdpMid)
        try await connection.add(rtcCandidate)
        guard !closed, !Task.isCancelled, ICECandidateType(sdp: candidate.candidate) == .relay else { return }
        // An already selected peer-reflexive candidate can become relay in place.
        remoteRelayCheck?.cancel()
        remoteRelayCheck = Task { [weak self] in
            guard let self else { return }
            await pathMonitor.refreshAfterRemoteRelayCandidate(readSelectedPair: readFreshSelectedPair)
        }
    }

    private func beginClose() -> Bool {
        guard !closed else { return false }
        closed = true
        networkMonitor?.cancel()
        networkMonitor = nil
        videoTransport.update(.closed)
        recoveryLog?.stop()
        videoBitrateFloorTask?.cancel()
        videoBitrateFloorTask = nil
        sharedDisplaySender = nil
        decodedQuality.close()
        refinementReceipts?.setEnabled(false)
        sendRefinementReceipts?.cancel()
        sendRefinementReceipts = nil
        videoRefinementChannel?.delegate = nil
        videoRefinementChannel?.close()
        videoRefinementChannel = nil
        iceDisconnectionCheck?.cancel()
        iceDisconnectionCheck = nil
        onICEConnectivityChange = nil
        remoteRelayCheck?.cancel()
        remoteRelayCheck = nil
        pathMonitor.close()
        receiver = InputChannelReceiver()
        onCursor = nil
        onInput = nil
        onPointer = nil
        onTransfer = nil
        video?.setTrack(nil)
        candidateOutput.finish()
        inputChannel?.delegate = nil
        inputChannel?.close()
        inputChannel = nil
        pointerChannel?.delegate = nil
        pointerChannel?.close()
        pointerChannel = nil
        rtcTransferChannel?.delegate = nil
        rtcTransferChannel?.close()
        rtcTransferChannel = nil
        return true
    }

    func close() {
        if beginClose() { connection.close() }
    }

    func closeWithFinalStatistics() -> Task<PeerStatistics?, Never> {
        guard beginClose() else { return Task { nil } }
        // The host has stopped feeding the RTP stream. Keep it briefly for its final report.
        let response = statisticsResponse()
        return Task {
            let timeout = Task {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
                response.continuation.finish()
            }
            var reports = response.stream.makeAsyncIterator()
            let finalReport = await reports.next()
            timeout.cancel()
            connection.close()
            return finalReport
        }
    }

    nonisolated func peerConnection(_ connection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        candidateInterfaces.withLock { $0.add(candidate.sdp) }
        candidateOutput.yield(ICECandidate(
            candidate: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: Int(candidate.sdpMLineIndex)
        ))
    }

    nonisolated func peerConnection(_ connection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        guard let kind = SessionDataChannelLabel(rawValue: dataChannel.label) else { return }
        // Enqueue adoption before any receive or close callback from the delegate.
        DispatchQueue.main.async { [weak self] in
            guard let self, !closed else { return }
            switch kind {
            case .input:
                guard inputChannel == nil else { return }
                inputChannel = dataChannel
                dataChannelDidChangeState(dataChannel)
                openRefinementFeedback()
            case .pointer:
                guard pointerChannel == nil else { return }
                pointerChannel = dataChannel
                dataChannelDidChangeState(dataChannel)
            case .transfer:
                guard rtcTransferChannel == nil else { return }
                rtcTransferChannel = dataChannel
                if dataChannel.readyState == .open { onTransfer?(.opened) }
            case .videoRefinement:
                guard sharedDisplaySender != nil, refinementReceipts != nil, videoRefinementChannel == nil else { return }
                videoRefinementChannel = dataChannel
                dataChannelDidChangeState(dataChannel)
            }
        }
        dataChannel.delegate = self
    }

    nonisolated func peerConnection(_ connection: RTCPeerConnection, didChange state: RTCSignalingState) {}
    nonisolated func peerConnection(_ connection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ connection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ connection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ connection: RTCPeerConnection, didChange state: RTCIceConnectionState) {
        if state == .failed { reportFailure(.iceFailed) }
    }

    @objc(peerConnection:didChangeStandardizedIceConnectionState:)
    nonisolated func peerConnection(_ connection: RTCPeerConnection, didChangeStandardizedIceConnectionState state: RTCIceConnectionState) {
        Task { @MainActor [weak self] in
            guard let self, state != lastICEState else { return }
            lastICEState = state
            let label: String = switch state {
            case .new: "new"
            case .checking: "checking"
            case .connected: "connected"
            case .completed: "completed"
            case .failed: "failed"
            case .disconnected: "disconnected"
            case .closed: "closed"
            case .count: "count"
            @unknown default: "unknown(\(state.rawValue))"
            }
            iceLogger.notice("ICE state=\(label, privacy: .public)")
            guard !closed else { return }
            iceDisconnectionCheck?.cancel()
            iceDisconnectionCheck = nil
            if state == .failed {
                await pathMonitor.report(.iceFailed)
                return
            }
            if state == .connected || state == .completed {
                onICEConnectivityChange?(.restored)
            }
            guard state == .disconnected else { return }
            onICEConnectivityChange?(.disconnected)
            // WebRTC reports a newly selected pair, but does not report clearing it.
            iceDisconnectionCheck = Task { [weak self] in
                while !Task.isCancelled, let self {
                    await pathMonitor.refreshAfterDisconnection(readSelectedPair: readFreshSelectedPair)
                    do { try await Task.sleep(for: .milliseconds(250)) }
                    catch { return }
                }
            }
        }
    }

    nonisolated func peerConnection(_ connection: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
        videoTransport.update(state)
        decodedQuality.connectionChanged(state)
        if state == .failed { reportFailure(.failed) }
    }

    private nonisolated func reportFailure(_ path: PeerPath) {
        Task { @MainActor [weak self] in await self?.pathMonitor.report(path) }
    }

    nonisolated func peerConnection(
        _ connection: RTCPeerConnection, didChangeLocalCandidate local: RTCIceCandidate,
        remoteCandidate remote: RTCIceCandidate, lastReceivedMs: Int32, changeReason: String
    ) {
        let path = PeerPath(localCandidateType: ICECandidateType(sdp: local.sdp),
                            remoteCandidateType: ICECandidateType(sdp: remote.sdp))
        Task { @MainActor [weak self] in await self?.pathMonitor.report(path) }
    }
    nonisolated func peerConnection(_ connection: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ connection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {
        candidateInterfaces.withLock { interfaces in
            for candidate in candidates { interfaces.remove(candidate.sdp) }
        }
    }
}

private extension RTCStatistics {
    func number(_ key: String) -> Double? {
        guard let number = (values[key] as? NSNumber)?.doubleValue, number.isFinite else { return nil }
        return number
    }
}

extension PeerStatistics.CandidatePair {
    package init(
        local: [String: NSObject]?, remote: [String: NSObject]?, roundTripTimeSeconds: Double?,
        localNetworkInterface: VideoNetworkInterface? = nil, bytesSent: Double? = nil
    ) {
        let localType = (local?["candidateType"] as? String).flatMap(ICECandidateType.init(rawValue:))
        let remoteType = (remote?["candidateType"] as? String).flatMap(ICECandidateType.init(rawValue:))
        let qualifiesForLANBitrateFloor = localType == .host && remoteType == .host
            && Self.isLANAddress(local?["address"] as? String)
            && Self.isLANAddress(remote?["address"] as? String)
        self.init(
            localType: localType, remoteType: remoteType, roundTripTimeSeconds: roundTripTimeSeconds,
            localNetworkInterface: localNetworkInterface, qualifiesForLANBitrateFloor: qualifiesForLANBitrateFloor,
            bytesSent: bytesSent
        )
    }

    private static func isLANAddress(_ address: String?) -> Bool {
        guard let address else { return false }
        if let ipv4 = IPv4Address(address) {
            let bytes = ipv4.rawValue
            switch bytes[0] {
            case 10: return true
            case 172: return (16...31).contains(bytes[1])
            case 192: return bytes[1] == 168
            case 169: return bytes[1] == 254
            default: return false
            }
        }
        guard let ipv6 = IPv6Address(address) else { return false }
        let bytes = ipv6.rawValue
        let isUniqueLocal = bytes[0] & 0xfe == 0xfc
        let isLinkLocal = bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
        return isUniqueLocal || isLinkLocal
    }
}

private final class VideoTransport: Sendable {
    private let state = Mutex(RTCPeerConnectionState.new)

    var isConnected: Bool { state.withLock { $0 == .connected } }

    func update(_ nextState: RTCPeerConnectionState) {
        state.withLock { state in
            if state != .closed { state = nextState }
        }
    }
}

// The source and capturer stay immutable and receive frames on a single capture queue.
private final class WebRTCSharedDisplayTrack: SharedDisplayVideoSink, @unchecked Sendable {
    private let source: RTCVideoSource
    private let capturer: RTCVideoCapturer
    private let transport: VideoTransport
    private let refinementReceipts: VideoRefinementReceipts?
    private let lastTimestamp = Mutex<Int64?>(nil)
    var confirmsRefinementDelivery: Bool { refinementReceipts?.isEnabled == true }

    init(source: RTCVideoSource, transport: VideoTransport, refinementReceipts: VideoRefinementReceipts?) {
        self.source = source
        capturer = RTCVideoCapturer(delegate: source)
        self.transport = transport
        self.refinementReceipts = refinementReceipts
    }

    func capture(
        _ buffer: CVPixelBuffer, timestampNanoseconds: Int64, options: SharedDisplayFrameOptions
    ) -> Bool {
        guard transport.isConnected else { return false }
        // The native source truncates these timestamps to microseconds.
        let timestamp = lastTimestamp.withLock { lastTimestamp in
            let next = max(timestampNanoseconds, lastTimestamp.map { $0 + 1_000 } ?? timestampNanoseconds)
            lastTimestamp = next
            return next
        }
        let rtcBuffer = options.forceKeyFrame || options.onEncoded != nil || options.onDelivered != nil || options.refinementAge > .zero
            ? SharedDisplayVideoBuffer(pixelBuffer: buffer, options: options)
            : RTCCVPixelBuffer(pixelBuffer: buffer)
        let frame = RTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: timestamp)
        source.capturer(capturer, didCapture: frame)
        return true
    }
}
