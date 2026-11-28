import Foundation
import RemoteCore
import Synchronization
import Testing

@Test @MainActor func clipboardTransferCopiesInBothDirectionsWithoutEchoingRemoteWrites() throws {
    let pair = ClipboardPair()
    defer { pair.close() }

    pair.controllerChannel.receive(try pair.collectCopy("来自主机 🖥", from: .host))
    pair.deliver()
    #expect(pair.controllerClipboard.text == "来自主机 🖥")

    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    pair.hostChannel.receive(try pair.collectCopy("来自控制端 ⌘", from: .controller))
    pair.deliver()
    #expect(pair.hostClipboard.text == "来自控制端 ⌘")

    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.isEmpty)
}

@Test(arguments: [
    [.rtf: Data(#"{\rtf1\b 粗体}"#.utf8), .html: Data("<b>粗体</b>".utf8)],
    [.png: Data([0x89, 0x50, 0x4E, 0x47, 0x00]), .tiff: Data([0x49, 0x49, 0x2A, 0x00, 0xFF])],
    [.plainText: Data("普通文字".utf8), .html: Data("<em>普通文字</em>".utf8), .png: Data([0, 255, 128])],
] as [[ClipboardFormat: Data]]) @MainActor func clipboardTransferCopiesEveryFormatInBothDirectionsWithoutEcho(
    contents: [ClipboardFormat: Data]
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }

    pair.controllerChannel.receive(try pair.collectCopy(contents, from: .host))
    pair.deliver()
    #expect(pair.controllerClipboard.firstItemContents == contents)
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    pair.hostChannel.receive(try pair.collectCopy(contents, from: .controller))
    pair.deliver()
    #expect(pair.hostClipboard.firstItemContents == contents)
    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.isEmpty)
}

@Test @MainActor func clipboardTransferPreservesItemAndFormatOrderAndCountsAllItems() {
    let pair = ClipboardPair()
    defer { pair.close() }

    let items: ClipboardContents = [
        [.init(.rtf, Data("rtf".utf8)), .init(.plainText, Data("first".utf8))],
        [.init(.png, Data([0xFF])), .init(.html, Data("<b>second</b>".utf8))],
        [.init(.png, Data([0x00, 0xAA]))],
    ]
    pair.hostClipboard.copy(items)
    pair.host.checkClipboard()
    pair.deliver()
    #expect(pair.controllerClipboard.items == items)
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    let reversedItems = Array(items.reversed())
    pair.controllerClipboard.copy(reversedItems)
    pair.controller.checkClipboard()
    pair.deliver()
    #expect(pair.hostClipboard.items == reversedItems)

    let largeItem = [ClipboardRepresentation(.png, Data(repeating: 0xA1, count: 11 * 1024 * 1024))]
    pair.controllerClipboard.copy([largeItem, largeItem])
    pair.controller.checkClipboard()
    #expect(pair.oversizeNoticeCount == 1)
    #expect(pair.controllerChannel.sent.isEmpty)
    #expect(pair.hostClipboard.items == reversedItems)
}

@Test(arguments: [false, true]) @MainActor func clipboardTransferRejectsCopiesOverTheItemOrFormatLimit(
    tooManyFormats: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let entry = ClipboardRepresentation(.plainText, Data([0x41]))
    let contents = tooManyFormats ? [Array(repeating: entry, count: 33)] : Array(repeating: [entry], count: 257)
    pair.hostClipboard.copy(contents)
    pair.host.checkClipboard()

    let packet = try #require(pair.hostChannel.sent.first)
    #expect(try JSONDecoder().decode(TransferControl.self, from: packet.data).reason == .clipboardTooManyItems)
    #expect(pair.hostChannel.sent.count == 1)
    pair.deliver()
    #expect(pair.controllerClipboard.items.isEmpty)
}

@Test(arguments: [false, true]) @MainActor func clipboardTransferRejectsManifestsOverTheItemOrFormatLimit(
    tooManyFormats: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.copy("保留目标剪贴板")
    pair.controller.checkClipboard()
    pair.deliver()

    let entry = #"{"format":"text/plain","byteCount":0}"#
    let items = tooManyFormats
        ? ["[" + Array(repeating: entry, count: 33).joined(separator: ",") + "]"]
        : Array(repeating: "[\(entry)]", count: 257)
    let manifest = Data(("[" + items.joined(separator: ",") + "]").utf8)
    let id = UUID()
    let start = try JSONEncoder().encode(TransferControl(.start, id: id, byteCount: 0,
                                                        manifestByteCount: manifest.count, revision: 2))
    let chunk = TransferChunk(id: id, sequence: 0, payload: manifest)
    pair.controllerChannel.receive([(start, false), (chunk.encode(), true)])

    let response = try #require(pair.controllerChannel.sent.first)
    #expect(try JSONDecoder().decode(TransferControl.self, from: response.data).reason == .invalidContent)
    #expect(pair.controllerClipboard.text == "保留目标剪贴板")
}

@Test @MainActor func clipboardTransferPausesLargeImagesAtHighWaterAndResumesAtLowWater() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let contents: [ClipboardFormat: Data] = [
        .png: Data(repeating: 0xAB, count: 512 * 1024),
        .tiff: Data([0x49, 0x49, 0x2A, 0x00, 0xFF]),
    ]

    pair.hostClipboard.copy(contents)
    pair.host.checkClipboard()
    try #require(pair.hostChannel.sent.contains { $0.isBinary })
    let queued = pair.hostChannel.sent.count

    pair.hostChannel.bufferedAmount = 512 * 1024
    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.count == queued)

    pair.hostChannel.bufferedAmount = 256 * 1024
    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.count == queued)

    pair.hostChannel.bufferedAmount = 128 * 1024
    var packets = try pair.hostChannel.collectTransfer(from: pair.host, maximumChecks: 16)
    let end = packets.removeLast()
    let chunks = packets.filter { $0.isBinary }
    #expect(chunks.count > 1)
    #expect(chunks.allSatisfy { $0.data.count <= 65_536 })
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.items.isEmpty)
    pair.controllerChannel.receive([end])
    #expect(pair.controllerClipboard.firstItemContents == contents)
}

@Test(arguments: [false, true]) @MainActor func clipboardTransferReplacesThePendingCopyOnlyAfterValidation(
    invalidThird: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.deferNextWrite = true

    let first = try pair.collectCopy("第一份", from: .host)
    let second = try pair.collectCopy("第二份", from: .host)
    var third = try pair.collectCopy("第三份", from: .host)
    if invalidThird {
        let index = try #require(third.lastIndex { $0.isBinary })
        third[index].data[third[index].data.count - 1] = 0xFF
    }
    pair.controllerChannel.receive(first)
    pair.controllerChannel.receive(second)
    pair.controllerChannel.receive(third)
    #expect(pair.controllerClipboard.items.isEmpty)

    if invalidThird {
        let response = try #require(pair.controllerChannel.sent.first)
        let error = try JSONDecoder().decode(TransferControl.self, from: response.data)
        let start = try JSONDecoder().decode(TransferControl.self, from: third[0].data)
        #expect(error.transferID == start.transferID)
        #expect(error.reason == .invalidContent)
    }
    pair.controllerClipboard.completeDeferredWrite()
    #expect(pair.controllerClipboard.text == (invalidThird ? "第二份" : "第三份"))
    #expect(pair.controllerClipboard.changeCount == 2)
}

@Test @MainActor func clipboardTransferAccepts20MiBButNotOneByteMore() async throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let text = String(repeating: "é", count: 10 * 1024 * 1024)

    pair.hostClipboard.copy(text + "A")
    pair.host.checkClipboard()
    try #require(pair.hostChannel.sent.count == 1)
    let packet = try #require(pair.hostChannel.sent.first)
    #expect(!packet.isBinary)
    #expect(try JSONDecoder().decode(TransferControl.self, from: packet.data).reason == .clipboardTooLarge)
    pair.deliver()

    pair.controllerChannel.receive(try pair.collectCopy(text, from: .host))
    try #require(await pair.waitFor { pair.controllerClipboard.changeCount != 0 })
    let matches = pair.controllerClipboard.text == text
    #expect(matches)
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferLimitsTheWholeCopyAndReportsOnce(
    fromHost: Bool
) async throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let (clipboard, sender, channel, receiver, destination) = pair.direction(fromHost: fromHost)
    let exactLimit: [ClipboardFormat: Data] = [
        .png: Data(repeating: 0xFF, count: 18 * 1024 * 1024),
        .tiff: Data(repeating: 0xFE, count: 2 * 1024 * 1024),
    ]
    clipboard.copy(exactLimit)
    sender.checkClipboard()
    try #require(await pair.waitFor { !channel.sent.isEmpty })
    let packets = try channel.collectTransfer(from: sender, maximumChecks: 100)
    receiver.receive(packets)
    try #require(await pair.waitFor { destination.changeCount != 0 })
    pair.deliver()
    let arrivedIntact = destination.firstItemContents == exactLimit
    #expect(arrivedIntact)
    #expect(pair.oversizeNoticeCount == 0)

    // Each format is below the cap individually, but together they exceed it by one byte.
    clipboard.copy(exactLimit.merging([.plainText: Data([0x41])]) { _, newer in newer })
    if fromHost {
        channel.bufferedAmount = 512 * 1024
        sender.checkClipboard()
        #expect(channel.sent.isEmpty)
        channel.bufferedAmount = 128 * 1024
    }
    for _ in 0..<3 { sender.checkClipboard() }
    #expect(channel.sent.allSatisfy { !$0.isBinary })
    #expect(channel.sent.count == (fromHost ? 1 : 0))
    pair.deliver()
    #expect(pair.oversizeNoticeCount == 1)
    let keptPrevious = destination.firstItemContents == exactLimit
    #expect(keptPrevious)
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferReportsOversizeWhileAnEarlierCopyIsBackpressured(
    fromHost: Bool
) {
    let pair = ClipboardPair()
    defer { pair.close() }
    let (clipboard, sender, channel, _, destination) = pair.direction(fromHost: fromHost)
    clipboard.copy([.png: Data(repeating: 0xA1, count: 512 * 1024)])
    sender.checkClipboard()
    pair.deliver()
    channel.bufferedAmount = 512 * 1024

    clipboard.copy([.png: Data(repeating: 0xFF, count: 20 * 1024 * 1024 + 1)])
    sender.checkClipboard()
    clipboard.copy("背压期间的下一次复制")
    sender.checkClipboard()

    channel.bufferedAmount = 128 * 1024
    for _ in 0..<16 {
        sender.checkClipboard()
        pair.deliver()
    }
    #expect(pair.oversizeNoticeCount == 1)
    #expect(destination.text == "背压期间的下一次复制")
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferConvergesWhenBothSidesCopy(
    hostDeliversFirst: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let hostPackets = try pair.collectCopy("主机同时复制", from: .host)
    let controllerPackets = try pair.collectCopy("控制端同时复制", from: .controller)
    if hostDeliversFirst {
        pair.controllerChannel.receive(hostPackets)
        pair.hostChannel.receive(controllerPackets)
    } else {
        pair.hostChannel.receive(controllerPackets)
        pair.controllerChannel.receive(hostPackets)
    }
    pair.deliver()
    #expect(pair.hostClipboard.text == "控制端同时复制")
    #expect(pair.controllerClipboard.text == "控制端同时复制")

    pair.controllerChannel.receive(try pair.collectCopy("主机稍后复制", from: .host))
    #expect(pair.controllerClipboard.text == "主机稍后复制")
}

@Test @MainActor func clipboardTransferKeepsLocalCopyMadeBeforeAnOlderTransferFinishes() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    var packets = try pair.collectCopy("控制端先复制", from: .controller)
    let end = packets.removeLast()
    pair.hostChannel.receive(packets)

    let hostText = "主机后复制，尚未轮询"
    pair.hostClipboard.copy(hostText)
    pair.hostChannel.receive([end])
    let hostPackets = try pair.hostChannel.collectTransfer(from: pair.host, maximumChecks: hostText.utf8.count + 2)
    pair.controllerChannel.receive(hostPackets)
    #expect(pair.hostClipboard.text == hostText)
    #expect(pair.controllerClipboard.text == hostText)
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferKeepsOversizedLocalCopyMadeDuringReceive(
    checkedBeforeEnd: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    var packets = try pair.collectCopy("旧传输", from: .host)
    let end = packets.removeLast()
    pair.controllerChannel.receive(packets)

    let localText = String(repeating: "é", count: 10 * 1024 * 1024) + "A"
    pair.controllerClipboard.copy(localText)
    let localChangeCount = pair.controllerClipboard.changeCount
    if checkedBeforeEnd { pair.controller.checkClipboard() }
    pair.controllerChannel.receive([end])
    pair.controller.checkClipboard()

    let keptLocalText = pair.controllerClipboard.text == localText
    #expect(keptLocalText)
    #expect(pair.controllerClipboard.changeCount == localChangeCount)
    let sentContent = pair.controllerChannel.sent.contains { packet in
        if packet.isBinary { return true }
        return (try? JSONDecoder().decode(TransferControl.self, from: packet.data))?.type == .start
    }
    #expect(!sentContent)

    pair.controllerChannel.receive(try pair.collectCopy("主机稍后复制", from: .host))
    let receivedNextCopy = pair.controllerClipboard.text == "主机稍后复制"
    #expect(receivedNextCopy)
}

private enum ClipboardReadInterruption: Sendable {
    case newCopy, disableAndReenable, closeAndReopen
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferEnablesOnlyAfterBothBaselinesAreReady(
    delaysHost: Bool
) {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controller.setEnabled(false)
    pair.deliver()
    let (source, sender, _, _, destination) = pair.direction(fromHost: delaysHost)
    let text = "同步开启后立即复制"
    source.deferNextObservation = true
    pair.onSyncStatus = { status in
        if status == .enabled { source.copy(text) }
    }

    pair.controller.setEnabled(true)
    pair.deliver()
    #expect(pair.syncStatus == .awaitingHost)

    source.completeDeferredObservation()
    pair.deliver()
    #expect(pair.syncStatus == .enabled)
    sender.checkClipboard()
    pair.deliver()
    #expect(destination.text == text)
}

private enum SystemClipboardInterleaving: CaseIterable, Sendable {
    case changePreference, reopenChannel, receiveRemoteCopy
}

@Test(arguments: SystemClipboardInterleaving.allCases)
@MainActor private func clipboardTransferSerializesSystemAccessDuringARead(
    _ interleaving: SystemClipboardInterleaving
) async throws {
    let system = TestSystemPasteboard()
    defer { system.releaseRead.signal() }
    let clipboard = SystemClipboard(observeChange: system.observeChange, loadItems: system.loadItems,
                                    prepareContents: system.prepareContents)
    let pair = ClipboardPair(controllerAdapter: clipboard)
    defer { pair.close() }
    try #require(await pair.waitFor(.seconds(2)) {
        pair.deliver()
        return pair.syncStatus == .enabled
    })
    system.copy(Data([0xA1]))
    pair.controller.checkClipboard()
    try #require(await pair.waitFor(.seconds(2)) {
        pair.controller.checkClipboard()
        return system.isReadBlocked
    })

    let remote: [ClipboardFormat: Data] = [.plainText: Data("远端剪贴板".utf8), .tiff: Data([0x49, 0x49])]
    switch interleaving {
    case .reopenChannel:
        pair.close()
        system.copy(Data([0xA2]))
        pair.hostChannel.open()
        pair.controllerChannel.open()
        pair.deliver()
    case .changePreference:
        pair.controller.setEnabled(false)
        pair.deliver()
        system.copy(Data([0xA2]))
        pair.controller.setEnabled(true)
        pair.deliver()
    case .receiveRemoteCopy:
        pair.controllerChannel.receive(try pair.collectCopy(remote, from: .host))
    }

    #expect(pair.syncStatus == (interleaving == .receiveRemoteCopy ? .enabled : .awaitingHost))
    #expect(system.isReadBlocked)
    #expect(system.maximumConcurrentAccesses == 1)
    #expect(system.mainAccessCount == 0)
    #expect(system.writtenFormats.isEmpty)
    system.releaseRead.signal()
    if interleaving != .receiveRemoteCopy {
        try #require(await pair.waitFor(.seconds(2)) {
            pair.deliver()
            return pair.syncStatus == .enabled
        })
        pair.controllerChannel.receive(try pair.collectCopy(remote, from: .host))
    }
    try #require(await pair.waitFor(.seconds(2)) {
        pair.controller.checkClipboard()
        return system.writtenFormats == remote && !pair.controllerChannel.sent.isEmpty
    })
    pair.deliver()
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    let hostCount = pair.hostClipboard.changeCount
    let freshImage = Data([0xA3])
    system.copy(freshImage)
    pair.controller.checkClipboard()
    try #require(await pair.waitFor(.seconds(2)) {
        pair.controller.checkClipboard()
        pair.controllerChannel.drain(to: pair.hostChannel)
        return pair.hostClipboard.firstItemContents == [.png: freshImage]
    })
    #expect(pair.hostClipboard.changeCount == hostCount + 1)
    #expect(system.maximumConcurrentAccesses == 1)
    #expect(system.mainAccessCount == 0)
}

@Test @MainActor func clipboardTransferSendsAppCopiesThroughTheSameQueueAsOtherClipboardAccess() async throws {
    let system = TestSystemPasteboard()
    defer { system.releaseRead.signal() }
    let clipboard = SystemClipboard(observeChange: system.observeChange, loadItems: system.loadItems,
                                    prepareContents: system.prepareContents)
    let pair = ClipboardPair(controllerAdapter: clipboard)
    defer { pair.close() }
    try #require(await pair.waitFor(.seconds(2)) {
        pair.deliver()
        return pair.syncStatus == .enabled
    })
    system.copy(Data([0xA1]))
    pair.controller.checkClipboard()
    try #require(await pair.waitFor(.seconds(2)) {
        pair.controller.checkClipboard()
        return system.isReadBlocked
    })

    let text = "诊断信息由本机复制"
    let copy = Task { await clipboard.copyText(text) }
    await Task.yield()
    #expect(system.isReadBlocked)
    system.releaseRead.signal()
    #expect(await copy.value)

    try #require(await pair.waitFor(.seconds(2)) {
        pair.controller.checkClipboard()
        pair.deliver()
        return pair.hostClipboard.text == text
    })
    #expect(system.maximumConcurrentAccesses == 1)
    #expect(system.mainAccessCount == 0)
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferUsesRemoteCopyWhenPendingLocalReadCannotSync(
    oversized: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.deferNextRead = true
    pair.controllerClipboard.nextSnapshot = oversized ? .tooLarge : .readFailed
    pair.controllerClipboard.copy("不能同步的控制端复制")
    pair.controller.checkClipboard()

    pair.controllerChannel.receive(try pair.collectCopy("完整的主机复制", from: .host))
    #expect(pair.controllerClipboard.text == "不能同步的控制端复制")
    pair.controllerClipboard.completeDeferredRead()
    #expect(pair.controllerClipboard.text == "完整的主机复制")
    #expect(pair.oversizeNoticeCount == (oversized ? 1 : 0))
}

@Test @MainActor func clipboardTransferSendsACompletedReadWithoutWaitingForAnotherPoll() {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.deferNextRead = true
    pair.controllerClipboard.copy("获焦时复制")
    pair.controller.checkClipboard()

    pair.controllerClipboard.completeDeferredRead()
    pair.deliver()
    #expect(pair.hostClipboard.text == "获焦时复制")
}

@Test(arguments: [false, true])
@MainActor func clipboardTransferReportsMeasuredOversizeWithinTheSameSession(reopensChannel: Bool) {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostClipboard.deferNextRead = true
    pair.hostClipboard.nextSnapshot = .tooLarge
    pair.hostClipboard.copy("已经测量大小的复制")
    pair.host.checkClipboard()
    if reopensChannel {
        pair.close()
        pair.hostChannel.open()
        pair.controllerChannel.open()
        pair.deliver()
    }
    pair.hostClipboard.copy("较新的可同步复制")
    pair.host.checkClipboard()
    pair.hostClipboard.completeDeferredRead()
    pair.deliver()

    #expect(pair.oversizeNoticeCount == (reopensChannel ? 0 : 1))
    #expect(pair.controllerClipboard.text == "较新的可同步复制")
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferDoesNotApplyAnInvalidatedWrite(
    closesChannel: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.deferNextWrite = true
    pair.controllerChannel.receive(try pair.collectCopy("较旧的主机复制", from: .host))
    #expect(pair.controllerClipboard.changeCount == 0)
    if closesChannel {
        pair.close()
    } else {
        pair.controllerClipboard.copy("较新的控制端复制")
    }
    pair.controllerClipboard.completeDeferredWrite()
    pair.deliver()

    #expect(pair.controllerClipboard.text == (closesChannel ? nil : "较新的控制端复制"))
    #expect(pair.hostClipboard.text == (closesChannel ? "较旧的主机复制" : "较新的控制端复制"))
}

@Test(arguments: [false, true])
@MainActor func clipboardTransferPreservesANewSessionCopyAcrossAnAdmittedWrite(finishesBeforeReopen: Bool) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.deferNextAdmittedWrite = true
    pair.controllerChannel.receive(try pair.collectCopy("上一会话的写入", from: .host))
    #expect(pair.controllerClipboard.changeCount == 0)

    pair.close()
    if finishesBeforeReopen {
        pair.controllerClipboard.completeDeferredWrite()
        #expect(pair.controllerChannel.sent.isEmpty)
    }
    pair.hostChannel.open()
    pair.controllerChannel.open()
    pair.deliver()

    if !finishesBeforeReopen {
        #expect(pair.syncStatus == .awaitingHost)
        pair.controllerClipboard.completeDeferredWrite()
        #expect(pair.controllerChannel.sent.isEmpty)
        pair.controller.checkClipboard()
        pair.deliver()
    }
    #expect(pair.syncStatus == .enabled)

    let newText = "新会话的复制"
    pair.controllerChannel.receive(try pair.collectCopy(newText, from: .host))
    #expect(pair.controllerClipboard.text == newText)
    pair.deliver()
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)
}

@Test(arguments: [ClipboardReadInterruption.newCopy, .disableAndReenable, .closeAndReopen])
@MainActor private func clipboardTransferDiscardsAnOutdatedRead(_ interruption: ClipboardReadInterruption) throws {
    let pair = ClipboardPair()
    defer { pair.close() }

    pair.hostChannel.receive(try pair.collectCopy("原来的内容", from: .controller))
    pair.deliver()
    pair.controllerClipboard.deferNextRead = true
    pair.controllerClipboard.copy("尚未读完的内容")
    pair.controller.checkClipboard()

    let expected: String
    switch interruption {
    case .newCopy:
        expected = "后一次复制"
        pair.controllerClipboard.copy(expected)
        pair.controller.checkClipboard()
    case .disableAndReenable:
        expected = "原来的内容"
        pair.controller.setEnabled(false)
        pair.deliver()
        pair.controller.setEnabled(true)
        pair.deliver()
    case .closeAndReopen:
        expected = "原来的内容"
        pair.close()
        pair.hostChannel.open()
        pair.controllerChannel.open()
        pair.deliver()
    }

    pair.controllerClipboard.completeDeferredRead()
    pair.controller.checkClipboard()
    pair.deliver()
    #expect(pair.hostClipboard.text == expected)

    pair.hostChannel.receive(try pair.collectCopy("下一次正常复制", from: .controller))
    #expect(pair.hostClipboard.text == "下一次正常复制")
}

@Test @MainActor func clipboardTransferRejectsAnOversizedManifestBeforeReceivingItsBytes() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let id = UUID()
    let start = try JSONEncoder().encode(TransferControl(.start, id: id, byteCount: 1,
                                                        manifestByteCount: 512 * 1024 + 1, revision: 1))
    pair.controllerChannel.receive([(start, false)])

    let response = try #require(pair.controllerChannel.sent.first)
    #expect(try JSONDecoder().decode(TransferControl.self, from: response.data).reason == .invalidContent)
    pair.deliver()
    pair.controllerChannel.receive(try pair.collectCopy("下一次正常复制", from: .host))
    #expect(pair.controllerClipboard.text == "下一次正常复制")
}

@Test @MainActor func clipboardTransferPreservesAll256ItemsIncludingEmptyRepresentations() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let items = Array(repeating: [ClipboardRepresentation(.plainText, Data())], count: 256)
    pair.hostClipboard.copy(items)
    let packets = try pair.hostChannel.collectTransfer(from: pair.host, maximumChecks: 4)
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.items == items)
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferRejectsDuplicateOrOutOfOrderChunks(duplicate: Bool) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let text = String(repeating: "abc", count: 30_000)
    var packets = try pair.collectCopy(text, from: .host)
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
    pair.controllerChannel.receive(try pair.collectCopy("下一次正常传输", from: .host))
    #expect(pair.controllerClipboard.text == "下一次正常传输")
}

@Test(arguments: [
    #"[{"format":"text/html","byteCount":1},{"format":"text/html","byteCount":1}]"#,
    #"[{"format":"text/html","byteCount":-1},{"format":"image/png","byteCount":3}]"#,
    #"[{"format":"text/html","byteCount":1}]"#,
    #"[{"format":"image/png","byteCount":9223372036854775807}]"#,
]) @MainActor func clipboardTransferRejectsInvalidRepresentationManifests(_ manifest: String) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let id = UUID()
    let manifestData = Data("[\(manifest)]".utf8)
    let start = try JSONEncoder().encode(TransferControl(.start, id: id, byteCount: 2,
                                                        manifestByteCount: manifestData.count, revision: 1))
    let chunk = TransferChunk(id: id, sequence: 0, payload: manifestData + Data([0x41, 0x42]))
    let end = try JSONEncoder().encode(TransferControl(.end, id: id))
    pair.controllerChannel.receive([(start, false), (chunk.encode(), true), (end, false)])
    #expect(pair.controllerClipboard.items.isEmpty)
    let response = try #require(pair.controllerChannel.sent.first)
    #expect(try JSONDecoder().decode(TransferControl.self, from: response.data).reason == .invalidContent)
}

@Test @MainActor func clipboardTransferDoesNotResumePartialReceivesAfterChannelClose() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let contents: [ClipboardFormat: Data] = [.html: Data("<b>待传输</b>".utf8), .png: Data([0x89, 0x50, 0x4E, 0x47])]
    var packets = try pair.collectCopy(contents, from: .host)
    let end = packets.removeLast()
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.items.isEmpty)

    pair.close()
    pair.controllerChannel.receive([end])
    pair.controllerClipboard.copy("关闭之后")
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    pair.hostChannel.open()
    pair.controllerChannel.open()
    pair.deliver()
    pair.controllerChannel.receive([end])
    #expect(pair.controllerClipboard.firstItemContents == [.plainText: Data("关闭之后".utf8)])
}

@Test(arguments: [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian])
@MainActor func clipboardTransferRejectsNonUTF8Manifests(_ encoding: String.Encoding) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerClipboard.copy("保留原剪贴板")
    pair.controller.checkClipboard()
    pair.deliver()

    let id = UUID()
    let manifest = try #require(#"[[{"format":"text/html","byteCount":1}]]"#.data(using: encoding))
    let start = try JSONEncoder().encode(TransferControl(.start, id: id, byteCount: 1,
                                                        manifestByteCount: manifest.count, revision: 2))
    let chunk = TransferChunk(id: id, sequence: 0, payload: manifest + Data([0x41]))
    let end = try JSONEncoder().encode(TransferControl(.end, id: id))
    pair.controllerChannel.receive([(start, false), (chunk.encode(), true), (end, false)])

    #expect(pair.controllerClipboard.text == "保留原剪贴板")
    let response = try #require(pair.controllerChannel.sent.first)
    #expect(try JSONDecoder().decode(TransferControl.self, from: response.data).reason == .invalidContent)
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferRejectsMalformedPayload(oversized: Bool) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    var packets = try pair.collectCopy("A", from: .host)
    let index = try #require(packets.firstIndex { $0.isBinary })
    if oversized {
        packets[index].data.append(Data(repeating: 0, count: 65_536))
    } else {
        let packet = packets[index].data
        let bytes = packet.dropLast() + Data([0xFF])
        packets[index].data = bytes
    }
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.text == nil)
    let response = try #require(pair.controllerChannel.sent.first)
    #expect(try JSONDecoder().decode(TransferControl.self, from: response.data).reason == .invalidContent)
}

@Test @MainActor func clipboardTransferRetriesARejectedBinarySendInOrder() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.hostChannel.rejectNextBinarySend = true
    let text = "发送重试"
    pair.hostClipboard.copy(text)
    for _ in 0..<(text.utf8.count + 2) where pair.hostChannel.rejectNextBinarySend {
        pair.host.checkClipboard()
    }
    try #require(!pair.hostChannel.rejectNextBinarySend)
    pair.deliver()
    #expect(pair.controllerClipboard.text == nil)

    let packets = try pair.hostChannel.collectTransfer(from: pair.host, maximumChecks: text.utf8.count + 2)
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.text == text)
}

@Test @MainActor func clipboardTransferRecoversAfterADamagedStart() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    var packets = try pair.collectCopy("首个报文损坏", from: .host)
    packets[0] = (Data("{".utf8), isBinary: false)
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.text == nil)

    pair.controllerChannel.receive(try pair.collectCopy("下一次复制", from: .host))
    #expect(pair.controllerClipboard.text == "下一次复制")
}

@Test(arguments: [true, false]) @MainActor func clipboardTransferRecoversAfterAnInvalidEnd(malformedJSON: Bool) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    var packets = try pair.collectCopy("未收到有效结束报文", from: .host)
    packets.removeLast()
    let invalidEnd = malformedJSON ? Data("{".utf8) :
        try JSONEncoder().encode(TransferControl(.end, id: UUID()))
    packets.append((invalidEnd, isBinary: false))
    pair.controllerChannel.receive(packets)
    #expect(pair.controllerClipboard.text == nil)

    pair.controllerChannel.receive(try pair.collectCopy("下一次正常传输", from: .host))
    #expect(pair.controllerClipboard.text == "下一次正常传输")
}

@Test @MainActor func clipboardTransferIgnoresQueuedContentAcrossDisableAndReenable() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let queued = try pair.collectCopy("旧开关下排队的内容", from: .host)

    pair.controller.setEnabled(false)
    pair.controllerClipboard.copy("关闭期间复制的内容")
    pair.controller.setEnabled(true)
    pair.controllerChannel.receive(queued)
    pair.deliver()
    #expect(pair.controllerClipboard.text == "关闭期间复制的内容")
    #expect(pair.hostClipboard.text == "旧开关下排队的内容")

    pair.controllerChannel.receive(try pair.collectCopy("重新开启后的内容", from: .host))
    #expect(pair.controllerClipboard.text == "重新开启后的内容")
}

@Test(arguments: [
    ("start", "start"),
    ("start-mixed", "start"),
    ("end", "end"),
    ("cancel", "cancel"),
    ("ack", "ack"),
    ("error", "error"),
    ("error-clipboard-too-large", "error"),
    ("error-clipboard-too-many-items", "error"),
    ("clipboardSync", "clipboardSync"),
])
func clipboardTransferControlFixtureRoundTrip(_ fixture: String, _ kind: String) throws {
    let url = protocolFixtureRoot.appending(path: "transfer/\(fixture).json")
    let original = try Data(contentsOf: url)
    let decoded = try JSONDecoder().decode(TransferControl.self, from: original)
    #expect(decoded.type.rawValue == kind)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let canonical = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: original),
                                                options: [.sortedKeys])
    #expect(try encoder.encode(decoded) == canonical)
}

@Test @MainActor func clipboardTransferReceivesSharedMultiItemFixture() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let directory = protocolFixtureRoot.appending(path: "transfer")
    let start = try Data(contentsOf: directory.appending(path: "start-mixed.json"))
    let control = try JSONDecoder().decode(TransferControl.self, from: start)
    let manifest = try String(contentsOf: directory.appending(path: "clipboard-manifest.json"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let html = Data("<b>你好</b>".utf8)
    let text = Data("你好".utf8)
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x00])
    let payload = Data(manifest.utf8) + html + text + png
    let chunk = TransferChunk(id: control.transferID, sequence: 0, payload: payload)
    let end = try JSONEncoder().encode(TransferControl(.end, id: control.transferID))
    pair.controllerChannel.receive([(start, false), (chunk.encode(), true), (end, false)])
    #expect(pair.controllerClipboard.items == [[.init(.html, html), .init(.plainText, text)], [.init(.png, png)]])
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

    private final class Events {
        var oversizeCount = 0
        var syncStatus: ClipboardSyncStatus = .unavailable
        var onSyncStatus: ((ClipboardSyncStatus) -> Void)?
    }

    private let events = Events()
    var oversizeNoticeCount: Int { events.oversizeCount }
    var syncStatus: ClipboardSyncStatus { events.syncStatus }
    var onSyncStatus: ((ClipboardSyncStatus) -> Void)? {
        get { events.onSyncStatus }
        set { events.onSyncStatus = newValue }
    }

    init(controllerAdapter: (any Clipboard)? = nil) {
        let sleep: TransferSleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        host = ClipboardTransfer(clipboard: hostClipboard, channel: hostChannel, role: .host, sleep: sleep)
        controller = ClipboardTransfer(clipboard: controllerAdapter ?? controllerClipboard, channel: controllerChannel,
                                       role: .controller, sleep: sleep) { [events] event in
            switch event {
            case .clipboardTooLarge: events.oversizeCount += 1
            case let .statusChanged(status):
                events.syncStatus = status
                events.onSyncStatus?(status)
            case .clipboardTooManyItems: break
            }
        }
        hostChannel.open()
        controllerChannel.open()
        deliver()
    }

    func direction(fromHost: Bool) -> (
        source: TransferTestClipboard, sender: ClipboardTransfer, outbound: TransferTestChannel,
        inbound: TransferTestChannel, destination: TransferTestClipboard
    ) {
        if fromHost { return (hostClipboard, host, hostChannel, controllerChannel, controllerClipboard) }
        return (controllerClipboard, controller, controllerChannel, hostChannel, hostClipboard)
    }

    func deliver() {
        while !hostChannel.sent.isEmpty || !controllerChannel.sent.isEmpty {
            hostChannel.drain(to: controllerChannel)
            controllerChannel.drain(to: hostChannel)
        }
    }

    func waitFor(_ timeout: Duration = .seconds(15), _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    func collectCopy(_ text: String, from role: ClipboardTransfer.Role) throws -> [TransferTestChannel.Packet] {
        try collectCopy([.plainText: Data(text.utf8)], from: role)
    }

    func collectCopy(_ contents: [ClipboardFormat: Data], from role: ClipboardTransfer.Role) throws -> [TransferTestChannel.Packet] {
        let (clipboard, sender, channel) = switch role {
        case .host: (hostClipboard, host, hostChannel)
        case .controller: (controllerClipboard, controller, controllerChannel)
        }
        clipboard.copy(contents)
        let byteCount = contents.values.reduce(0) { $0 + $1.count }
        return try channel.collectTransfer(from: sender, maximumChecks: byteCount + 2)
    }

    func close() {
        hostChannel.close()
        controllerChannel.close()
    }
}

private final class TestSystemPasteboard: Sendable {
    private struct State {
        var count = 0
        var remoteWriteCount: Int?
        var contents: ClipboardContents = []
        var isReadBlocked = false
        var activeAccesses = 0
        var maximumConcurrentAccesses = 0
        var mainAccessCount = 0
        var writtenFormats: [ClipboardFormat: Data] = [:]
    }

    private let state = Mutex(State())
    let releaseRead = DispatchSemaphore(value: 0)
    var isReadBlocked: Bool { state.withLock { $0.isReadBlocked } }
    var maximumConcurrentAccesses: Int { state.withLock { $0.maximumConcurrentAccesses } }
    var mainAccessCount: Int { state.withLock { $0.mainAccessCount } }
    var writtenFormats: [ClipboardFormat: Data] { state.withLock { $0.writtenFormats } }

    func copy(_ image: Data) {
        state.withLock {
            $0.count += 1
            $0.contents = [[ClipboardRepresentation(.png, image)]]
        }
    }

    func observeChange() -> ClipboardChange? {
        duringAccess {
            state.withLock {
                return ClipboardChange(count: $0.count, isRemoteWrite: $0.remoteWriteCount == $0.count)
            }
        }
    }

    func loadItems() -> ClipboardReader.LoadedItems {
        let contents = duringAccess { state.withLock { $0.contents } }
        return .items(contents.map { item in
            item.map { representation in
                (representation.format, { [self] in
                    duringAccess {
                        if representation == ClipboardRepresentation(.png, Data([0xA1])) {
                            state.withLock { $0.isReadBlocked = true }
                            defer { state.withLock { $0.isReadBlocked = false } }
                            _ = releaseRead.wait(timeout: .now() + .seconds(5))
                            return nil
                        }
                        return representation.data
                    }
                })
            }
        })
    }

    func prepareContents(_ contents: ClipboardContents) -> SystemClipboard.PreparedWrite? {
        { [self] source in
            duringAccess {
                state.withLock {
                    $0.count += 1
                    $0.remoteWriteCount = source == .remote ? $0.count : nil
                    $0.contents = contents
                    $0.writtenFormats = Dictionary(uniqueKeysWithValues: (contents.first ?? []).map { ($0.format, $0.data) })
                    return .written(changeCount: $0.count)
                }
            }
        }
    }

    private func duringAccess<Result>(_ access: () -> Result) -> Result {
        state.withLock {
            $0.activeAccesses += 1
            $0.maximumConcurrentAccesses = max($0.maximumConcurrentAccesses, $0.activeAccesses)
            if Thread.isMainThread { $0.mainAccessCount += 1 }
        }
        defer { state.withLock { $0.activeAccesses -= 1 } }
        return access()
    }
}

@MainActor private final class TransferTestClipboard: Clipboard {
    var deferNextObservation = false
    var deferNextRead = false
    var deferNextWrite = false
    var deferNextAdmittedWrite = false
    var nextSnapshot: ClipboardSnapshot?
    private var deferredRead: (() -> Void)?
    private var deferredObservation: (() -> Void)?
    private var deferredWrite: (() -> Void)?
    private var hasAdmittedWrite = false
    private var remoteWriteCount: Int?
    private(set) var changeCount = 0
    private(set) var items: ClipboardContents = []
    func observeChange(operation: ClipboardOperation, completion: @escaping @MainActor (ClipboardChange?) -> Void) {
        let observe: () -> Void = { [self] in
            completion(hasAdmittedWrite ? nil : ClipboardChange(count: changeCount, isRemoteWrite: changeCount == remoteWriteCount))
        }
        if deferNextObservation {
            deferNextObservation = false
            deferredObservation = observe
        } else {
            observe()
        }
    }

    func completeDeferredObservation() {
        let observe = deferredObservation
        deferredObservation = nil
        observe?()
    }
    var firstItemContents: [ClipboardFormat: Data] {
        Dictionary(uniqueKeysWithValues: items.first?.map { ($0.format, $0.data) } ?? [])
    }
    var text: String? { firstItemContents[.plainText].flatMap { String(data: $0, encoding: .utf8) } }

    func readContents(at changeCount: Int, maximumBytes: Int, operation: ClipboardOperation,
                      completion: @escaping @MainActor (ClipboardSnapshot) -> Void) {
        let snapshot = nextSnapshot ?? (changeCount == remoteWriteCount ? .readFailed : .contents(items))
        nextSnapshot = nil
        if deferNextRead {
            deferNextRead = false
            deferredRead = { completion(snapshot) }
        } else {
            completion(snapshot)
        }
    }

    func completeDeferredRead() {
        let complete = deferredRead
        deferredRead = nil
        complete?()
    }

    func writeContents(_ contents: ClipboardContents, at expectedCount: Int, operation: ClipboardOperation,
                       completion: @escaping @MainActor (ClipboardWriteResult) -> Void) {
        let write = { [weak self] in
            guard let self else { return }
            guard !self.hasAdmittedWrite, self.changeCount == expectedCount, operation.beginWrite() else {
                completion(.changed)
                return
            }
            let commit = { [weak self] in
                guard let self else { return }
                self.hasAdmittedWrite = false
                self.copy(contents)
                self.remoteWriteCount = self.changeCount
                completion(.written(changeCount: self.changeCount))
            }
            if self.deferNextAdmittedWrite {
                self.deferNextAdmittedWrite = false
                self.hasAdmittedWrite = true
                self.deferredWrite = commit
            } else {
                commit()
            }
        }
        if deferNextWrite {
            deferNextWrite = false
            deferredWrite = write
        } else {
            write()
        }
    }

    func completeDeferredWrite() {
        let complete = deferredWrite
        deferredWrite = nil
        complete?()
    }

    func copy(_ text: String) {
        copy([.plainText: Data(text.utf8)])
    }

    func copy(_ contents: [ClipboardFormat: Data]) {
        copy([ClipboardFormat.allCases.compactMap { format in
            contents[format].map { ClipboardRepresentation(format, $0) }
        }])
    }

    func copy(_ items: ClipboardContents) {
        self.items = items
        changeCount += 1
    }
}

@MainActor private final class TransferTestChannel: TransferChannel {
    typealias Packet = (data: Data, isBinary: Bool)

    var onTransfer: ((TransferChannelEvent) -> Void)?
    var bufferedAmount: UInt64?
    private(set) var sent: [Packet] = []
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
            let previousCount = sent.count
            sender.checkClipboard()
            if sent.count == previousCount { break }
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

    try host.createDataChannel(label: SessionDataChannelLabel.input.rawValue)
    try host.createDataChannel(label: SessionDataChannelLabel.transfer.rawValue)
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
