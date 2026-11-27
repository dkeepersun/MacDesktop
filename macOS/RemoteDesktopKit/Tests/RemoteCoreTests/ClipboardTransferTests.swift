import Foundation
import RemoteCore
import Testing

@Test @MainActor func clipboardTransferCopiesInBothDirectionsWithoutEchoingRemoteWrites() {
    let pair = ClipboardPair()
    defer { pair.close() }

    pair.hostClipboard.copy("来自主机 🖥")
    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.controllerClipboard.text == "来自主机 🖥")

    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    pair.controllerClipboard.copy("来自控制端 ⌘")
    pair.controller.checkClipboard()
    pair.deliver()
    #expect(pair.hostClipboard.text == "来自控制端 ⌘")

    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.isEmpty)
}

@Test @MainActor func clipboardTransferPausesAtHighWaterAndResumesAtLowWater() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let text = String(repeating: "传输📋", count: 16_000)

    pair.hostChannel.bufferedAmount = 512 * 1024
    pair.hostClipboard.copy(text)
    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.isEmpty)

    pair.hostChannel.bufferedAmount = 256 * 1024
    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.isEmpty)

    pair.hostChannel.bufferedAmount = 128 * 1024
    var packets = try pair.hostChannel.collectTransfer(from: pair.host, maximumChecks: text.utf8.count + 2)
    let end = packets.removeLast()
    let chunks = packets.filter { $0.isBinary }
    #expect(chunks.count > 1)
    #expect(chunks.allSatisfy { $0.data.count <= 65_536 })
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.text == nil)
    pair.controllerChannel.receive([end])
    #expect(pair.controllerClipboard.text == text)
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferConvergesWhenBothSidesCopy(
    hostDeliversFirst: Bool
) {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostClipboard.copy("主机同时复制")
    pair.controllerClipboard.copy("控制端同时复制")
    pair.host.checkClipboard()
    pair.controller.checkClipboard()

    if !hostDeliversFirst { pair.controllerChannel.drain(to: pair.hostChannel) }
    pair.deliver()
    #expect(pair.hostClipboard.text == "控制端同时复制")
    #expect(pair.controllerClipboard.text == "控制端同时复制")

    pair.hostClipboard.copy("主机稍后复制")
    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.controllerClipboard.text == "主机稍后复制")
}

@Test @MainActor func clipboardTransferKeepsLocalCopyMadeBeforeAnOlderTransferFinishes() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.copy("控制端先复制")
    pair.controller.checkClipboard()
    let lastPacket = pair.controllerChannel.sent.popLast()
    let end = try #require(lastPacket)
    pair.deliver()

    pair.hostClipboard.copy("主机后复制，尚未轮询")
    pair.hostChannel.onTransfer?(.message(end.data, isBinary: end.isBinary))
    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.hostClipboard.text == "主机后复制，尚未轮询")
    #expect(pair.controllerClipboard.text == "主机后复制，尚未轮询")
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferRejectsDuplicateOrOutOfOrderChunks(duplicate: Bool) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let text = String(repeating: "abc", count: 30_000)
    var packets = try pair.collectHostCopy(text)
    let chunkIndices = packets.indices.filter { packets[$0].isBinary }
    let first = try #require(chunkIndices.first)
    if duplicate {
        packets.insert(packets[first], at: first)
    } else {
        let second = try #require(chunkIndices.dropFirst().first)
        packets.swapAt(first, second)
    }
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.text == nil)
    let response = try #require(pair.controllerChannel.sent.first)
    let control = try JSONDecoder().decode(TransferControl.self, from: response.data)
    #expect(control.type == .error)

    pair.deliver()
    pair.controllerChannel.receive(try pair.collectHostCopy("下一次正常传输"))
    #expect(pair.controllerClipboard.text == "下一次正常传输")
}

@Test @MainActor func clipboardTransferDoesNotResumePartialReceivesAfterChannelClose() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostClipboard.copy("正在传输的内容")
    pair.host.checkClipboard()
    let lastPacket = pair.hostChannel.sent.popLast()
    let end = try #require(lastPacket)
    pair.deliver()
    #expect(pair.controllerClipboard.text == nil)

    pair.close()
    pair.controllerChannel.onTransfer?(.message(end.data, isBinary: end.isBinary))
    pair.controllerClipboard.copy("关闭之后")
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    pair.hostChannel.open()
    pair.controllerChannel.open()
    pair.deliver()
    pair.controllerChannel.onTransfer?(.message(end.data, isBinary: end.isBinary))
    #expect(pair.controllerClipboard.text == "关闭之后")
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferRejectsMalformedPayload(oversized: Bool) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostClipboard.copy("A")
    pair.host.checkClipboard()
    let index = try #require(pair.hostChannel.sent.firstIndex { $0.isBinary })
    if oversized {
        pair.hostChannel.sent[index].data.append(Data(repeating: 0, count: 65_536))
    } else {
        let packet = pair.hostChannel.sent[index].data
        let bytes = packet.dropLast() + Data([0xFF])
        pair.hostChannel.sent[index].data = bytes
    }
    pair.hostChannel.drain(to: pair.controllerChannel)
    #expect(pair.controllerClipboard.text == nil)
    let response = try #require(pair.controllerChannel.sent.first)
    #expect(try JSONDecoder().decode(TransferControl.self, from: response.data).reason == .invalidContent)
}

@Test @MainActor func clipboardTransferRetriesARejectedBinarySendInOrder() {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostChannel.rejectNextBinarySend = true
    pair.hostClipboard.copy("发送重试")
    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.controllerClipboard.text == nil)

    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.controllerClipboard.text == "发送重试")
}

@Test @MainActor func clipboardTransferRecoversAfterADamagedStart() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostClipboard.copy("首个报文损坏")
    pair.host.checkClipboard()
    try #require(!pair.hostChannel.sent.isEmpty)
    pair.hostChannel.sent[0] = (Data("{".utf8), isBinary: false)
    pair.deliver()
    #expect(pair.controllerClipboard.text == nil)

    pair.hostClipboard.copy("下一次复制")
    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.controllerClipboard.text == "下一次复制")
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferRecoversAfterAnInvalidEnd(malformedJSON: Bool) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    var packets = try pair.collectHostCopy("未收到有效结束报文")
    packets.removeLast()
    let invalidEnd = malformedJSON ? Data("{".utf8) :
        try JSONEncoder().encode(TransferControl(.end, id: UUID()))
    packets.append((invalidEnd, isBinary: false))
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.text == nil)

    pair.controllerChannel.receive(try pair.collectHostCopy("下一次正常传输"))
    #expect(pair.controllerClipboard.text == "下一次正常传输")
}

@Test @MainActor func clipboardTransferIgnoresQueuedContentAcrossDisableAndReenable() {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostClipboard.copy("旧开关下排队的内容")
    pair.host.checkClipboard()

    pair.controller.setEnabled(false)
    pair.controllerClipboard.copy("关闭期间复制的内容")
    pair.controller.setEnabled(true)
    pair.deliver()
    #expect(pair.controllerClipboard.text == "关闭期间复制的内容")
    #expect(pair.hostClipboard.text == "旧开关下排队的内容")

    pair.hostClipboard.copy("重新开启后的内容")
    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.controllerClipboard.text == "重新开启后的内容")
}

@Test(arguments: ["start", "end", "cancel", "ack", "error", "clipboardSync"])
func clipboardTransferControlFixtureRoundTrip(_ kind: String) throws {
    let url = protocolFixtureRoot.appending(path: "transfer/\(kind).json")
    let original = try Data(contentsOf: url)
    let decoded = try JSONDecoder().decode(TransferControl.self, from: original)
    #expect(decoded.type.rawValue == kind)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let canonical = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: original),
                                                options: [.sortedKeys])
    #expect(try encoder.encode(decoded) == canonical)
}

@Test func clipboardTransferBinaryFixtureRoundTrip() throws {
    let url = protocolFixtureRoot.appending(path: "transfer/chunk.hex")
    let hex = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    var packet = Data()
    var remaining = hex[...]
    while !remaining.isEmpty {
        packet.append(try #require(UInt8(remaining.prefix(2), radix: 16)))
        remaining = remaining.dropFirst(2)
    }
    let chunk = try #require(TransferChunk(packet: packet))
    #expect(chunk.id.uuidString == "01234567-89AB-4CDE-8FAB-0123456789AB")
    #expect(chunk.sequence == 0)
    #expect(chunk.payload == Data("你好".utf8))
    #expect(chunk.encode() == packet)
}

@MainActor private final class ClipboardPair {
    let hostClipboard = TransferTestClipboard()
    let controllerClipboard = TransferTestClipboard()
    let hostChannel = TransferTestChannel()
    let controllerChannel = TransferTestChannel()
    let host: ClipboardTransfer
    let controller: ClipboardTransfer

    init() {
        let sleep: TransferSleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        host = ClipboardTransfer(clipboard: hostClipboard, channel: hostChannel, role: .host, sleep: sleep)
        controller = ClipboardTransfer(clipboard: controllerClipboard, channel: controllerChannel,
                                       role: .controller, sleep: sleep)
        hostChannel.open()
        controllerChannel.open()
        deliver()
    }

    func deliver() {
        while !hostChannel.sent.isEmpty || !controllerChannel.sent.isEmpty {
            hostChannel.drain(to: controllerChannel)
            controllerChannel.drain(to: hostChannel)
        }
    }

    func collectHostCopy(_ text: String) throws -> [TransferTestChannel.Packet] {
        hostClipboard.copy(text)
        // Even one payload byte per check needs at most this many checks, including start and end.
        return try hostChannel.collectTransfer(from: host, maximumChecks: text.utf8.count + 2)
    }

    func close() {
        hostChannel.close()
        controllerChannel.close()
    }
}

@MainActor private final class TransferTestClipboard: ClipboardText {
    private(set) var changeCount = 0
    private(set) var text: String?

    func readText() -> String? { text }

    func writeText(_ text: String) -> Int? {
        copy(text)
        return changeCount
    }

    func copy(_ text: String) {
        self.text = text
        changeCount += 1
    }
}

@MainActor private final class TransferTestChannel: TransferChannel {
    typealias Packet = (data: Data, isBinary: Bool)

    var onTransfer: ((TransferChannelEvent) -> Void)?
    var bufferedAmount: UInt64?
    var sent: [Packet] = []
    var rejectNextBinarySend = false

    func open() {
        bufferedAmount = 0
        onTransfer?(.opened)
    }

    func close() {
        bufferedAmount = nil
        onTransfer?(.closed)
    }

    func sendTransfer(_ data: Data, isBinary: Bool) -> Bool {
        guard bufferedAmount != nil else { return false }
        if isBinary, rejectNextBinarySend {
            rejectNextBinarySend = false
            return false
        }
        sent.append((data, isBinary))
        return true
    }

    func collectTransfer(from sender: ClipboardTransfer, maximumChecks: Int) throws -> [Packet] {
        for _ in 0..<maximumChecks {
            sender.checkClipboard()
            if let last = sent.last, !last.isBinary,
               let control = try? JSONDecoder().decode(TransferControl.self, from: last.data),
               control.type == .end {
                break
            }
        }
        let last = try #require(sent.last)
        try #require(!last.isBinary)
        try #require(JSONDecoder().decode(TransferControl.self, from: last.data).type == .end)
        let packets = sent
        sent.removeAll()
        return packets
    }

    func receive(_ packets: [Packet]) {
        for packet in packets {
            onTransfer?(.message(packet.data, isBinary: packet.isBinary))
        }
    }

    func drain(to other: TransferTestChannel) {
        let packets = sent
        sent.removeAll()
        other.receive(packets)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func transferAndInputUseSeparateWebRTCLoopbackChannels() async throws {
    enum Event: Hashable { case hostTransferOpen, controllerTransferOpen, controllerInputOpen, control, chunk, input }
    let factory = WebRTCSessionFactory()
    let host = try factory.makePeer(iceServers: [], codec: .h264)
    let controller = try factory.makePeer(iceServers: [], codec: .h264)
    defer { host.close(); controller.close() }
    let hostTransfer = try #require(host.transferChannel)
    let controllerTransfer = try #require(controller.transferChannel)
    let events = AsyncStream<Event>.makeStream()
    let control = Data(#"{"type":"end","transferID":"01234567-89AB-4CDE-8FAB-0123456789AB"}"#.utf8)
    let chunk = Data(repeating: 0xAB, count: 65_536)
    let input = InputMessage(1, .keyDown("KeyA"))

    hostTransfer.onTransfer = { if case .opened = $0 { events.continuation.yield(.hostTransferOpen) } }
    controllerTransfer.onTransfer = {
        switch $0 {
        case .opened: events.continuation.yield(.controllerTransferOpen)
        case let .message(bytes, isBinary) where isBinary && bytes == chunk: events.continuation.yield(.chunk)
        case let .message(bytes, isBinary) where !isBinary && bytes == control: events.continuation.yield(.control)
        default: break
        }
    }
    controller.onInput = { if case .opened = $0 { events.continuation.yield(.controllerInputOpen) } }
    host.onInput = {
        if case let .message(message) = $0, message == input { events.continuation.yield(.input) }
    }

    try host.createDataChannel(label: inputChannelLabel)
    try host.createDataChannel(label: transferChannelLabel)
    try await controller.setRemoteDescription(host.makeOffer(), type: .offer)
    try await host.setRemoteDescription(controller.makeAnswer(), type: .answer)
    let hostICE = Task { for await candidate in host.localCandidates { try await controller.addRemoteCandidate(candidate) } }
    let controllerICE = Task { for await candidate in controller.localCandidates { try await host.addRemoteCandidate(candidate) } }
    let deadline = Task {
        try await Task.sleep(for: .seconds(8))
        events.continuation.finish()
    }
    defer { hostICE.cancel(); controllerICE.cancel(); deadline.cancel() }

    let opened: Set<Event> = [.hostTransferOpen, .controllerTransferOpen, .controllerInputOpen]
    let expected = opened.union([.control, .chunk, .input])
    var observed: Set<Event> = []
    for await event in events.stream {
        if observed.insert(event).inserted && observed == opened {
            #expect(hostTransfer.bufferedAmount != nil)
            #expect(controllerTransfer.bufferedAmount != nil)
            #expect(hostTransfer.sendTransfer(control, isBinary: false))
            #expect(hostTransfer.sendTransfer(chunk, isBinary: true))
            #expect(controller.sendInput(input))
        }
        if observed == expected { break }
    }
    #expect(observed == expected)
}
