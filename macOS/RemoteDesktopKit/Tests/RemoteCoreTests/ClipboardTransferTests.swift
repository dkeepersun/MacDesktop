import Darwin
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

@Test(arguments: [true, false]) @MainActor func clipboardFailureIsReportedOnBothEndsAndSyncRecovers(
    fromHost: Bool
) throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let direction = pair.direction(fromHost: fromHost)
    let id = UUID()
    let invalid = TransferControl(.start, id: id, contentType: "text/plain", byteCount: -1, revision: 1)
    direction.inbound.receive([(try JSONEncoder().encode(invalid), false)])
    pair.deliver()
    #expect(pair.hostFailures == [.invalidContent])
    #expect(pair.controllerFailures == [.invalidContent])

    direction.destination.failNextWrite = true
    direction.source.copy("第一次写入")
    direction.sender.checkClipboard()
    pair.deliver()
    #expect(pair.hostFailures == [.invalidContent, .clipboardWriteFailed])
    #expect(pair.controllerFailures == [.invalidContent, .clipboardWriteFailed])

    direction.source.copy("下一次复制")
    direction.sender.checkClipboard()
    pair.deliver()
    #expect(direction.destination.text == "下一次复制")
}

@Test(arguments: [true, false]) @MainActor func invalidLocalCopyNotifiesBothEndsAfterSendBackpressure(
    fromHost: Bool
) {
    let pair = ClipboardPair()
    defer { pair.close() }
    let direction = pair.direction(fromHost: fromHost)
    direction.outbound.rejectNextErrorSend = true
    direction.source.nextSnapshot = .readFailed
    direction.source.copy("无法读取")
    direction.sender.checkClipboard()
    #expect(direction.outbound.sent.isEmpty)
    direction.sender.checkClipboard()
    pair.deliver()
    #expect(pair.hostFailures == [.invalidContent])
    #expect(pair.controllerFailures == [.invalidContent])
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

@Test(.timeLimit(.minutes(1))) @MainActor func clipboardTransferAccepts20MiBButNotOneByteMore() async throws {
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

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func clipboardTransferLimitsTheWholeCopyAndReportsOnce(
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

@Test(.timeLimit(.minutes(1)), arguments: SystemClipboardInterleaving.allCases)
@MainActor private func clipboardTransferSerializesSystemAccessDuringARead(
    _ interleaving: SystemClipboardInterleaving
) async throws {
    let system = TestSystemPasteboard()
    defer { system.releaseRead.signal() }
    let clipboard = SystemClipboard(observeChange: system.observeChange, loadItems: system.loadItems,
                                    prepareContents: system.prepareContents)
    let pair = ClipboardPair(controllerAdapter: clipboard)
    defer { pair.close() }
    try #require(await pair.waitFor {
        pair.deliver()
        return pair.syncStatus == .enabled
    })
    system.copy(Data([0xA1]))
    pair.controller.checkClipboard()
    try #require(await pair.waitFor {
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
        try #require(await pair.waitFor {
            pair.deliver()
            return pair.syncStatus == .enabled
        })
        pair.controllerChannel.receive(try pair.collectCopy(remote, from: .host))
    }
    try #require(await pair.waitFor {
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
    try #require(await pair.waitFor {
        pair.controller.checkClipboard()
        pair.controllerChannel.drain(to: pair.hostChannel)
        return pair.hostClipboard.firstItemContents == [.png: freshImage]
    })
    #expect(pair.hostClipboard.changeCount == hostCount + 1)
    #expect(system.maximumConcurrentAccesses == 1)
    #expect(system.mainAccessCount == 0)
}

@Test(.timeLimit(.minutes(1)))
@MainActor func clipboardTransferSendsAppCopiesThroughTheSameQueueAsOtherClipboardAccess() async throws {
    let system = TestSystemPasteboard()
    defer { system.releaseRead.signal() }
    let clipboard = SystemClipboard(observeChange: system.observeChange, loadItems: system.loadItems,
                                    prepareContents: system.prepareContents)
    let pair = ClipboardPair(controllerAdapter: clipboard)
    defer { pair.close() }
    try #require(await pair.waitFor {
        pair.deliver()
        return pair.syncStatus == .enabled
    })
    system.copy(Data([0xA1]))
    pair.controller.checkClipboard()
    try #require(await pair.waitFor {
        pair.controller.checkClipboard()
        return system.isReadBlocked
    })

    let text = "诊断信息由本机复制"
    let copy = Task { await clipboard.copyText(text) }
    await Task.yield()
    #expect(system.isReadBlocked)
    system.releaseRead.signal()
    #expect(await copy.value)

    try #require(await pair.waitFor {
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

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func finderCopyPublishesOnlyReceivedURLsAndPreservesDirectories(
    fromHost: Bool
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let sourceDirectory = files.source.appendingPathComponent("资料", isDirectory: true)
    let nested = sourceDirectory.appendingPathComponent("子目录", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let note = Data("目录里的文件".utf8)
    try note.write(to: nested.appendingPathComponent("笔记.txt"))
    let empty = sourceDirectory.appendingPathComponent("空.txt")
    try Data().write(to: empty)
    try #require(chmod(empty.path, 0) == 0)
    let document = files.source.appendingPathComponent("文档.txt")
    let contents = Data(repeating: 0xCD, count: 2_300_000)
    try contents.write(to: document)
    try #require(chflags(document.path, UInt32(UF_IMMUTABLE)) == 0)
    defer { chflags(document.path, 0) }
    let link = sourceDirectory.appendingPathComponent("链接")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: document)
    try Data("原来的文档".utf8).write(to: files.destination.appendingPathComponent("文档.txt"))
    let existingDirectory = files.destination.appendingPathComponent("资料", isDirectory: true)
    try FileManager.default.createDirectory(at: existingDirectory, withIntermediateDirectories: false)
    try Data("原来的目录内容".utf8).write(to: existingDirectory.appendingPathComponent("现有.txt"))

    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    let direction = pair.direction(fromHost: fromHost)
    direction.source.copyFiles([sourceDirectory, document, link])
    direction.sender.checkClipboard()
    #expect(direction.destination.items.isEmpty)
    try #require(await pair.driveFileTransfers {
        direction.destination.items.count == 2 || !pair.fileFailures.isEmpty
    })
    try #require(pair.fileFailures.isEmpty)

    let published = [files.destination.appendingPathComponent("资料 (2)", isDirectory: true),
                     files.destination.appendingPathComponent("文档 (2).txt")]
    #expect(direction.destination.items == published.map {
        [.init(.fileURL, Data($0.absoluteString.utf8))]
    })
    #expect(try Data(contentsOf: published[0].appendingPathComponent("子目录/笔记.txt")) == note)
    #expect(try Data(contentsOf: published[0].appendingPathComponent("空.txt")).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: published[0].appendingPathComponent("链接").path))
    #expect(try Data(contentsOf: published[1]) == contents)
    #expect(try String(contentsOf: files.destination.appendingPathComponent("文档.txt"), encoding: .utf8) == "原来的文档")
    #expect(try FileManager.default.contentsOfDirectory(atPath: existingDirectory.path) == ["现有.txt"])
    #expect(files.receivedNames == ["资料", "资料 (2)", "文档.txt", "文档 (2).txt"])
    #expect(pair.skippedLinks == [2])
    #expect(pair.completedFiles.count == 2)
    for bytes in [pair.sentFileBytes, pair.receivedFileBytes] {
        #expect(bytes.first == 0)
        #expect(bytes.last == contents.count + note.count)
        #expect(bytes == bytes.sorted())
    }
    pair.deliver()
    #expect(pair.completedFiles.count == 2)
    #expect(direction.inbound.sent.isEmpty)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
@MainActor func finderCopySendsAFileUnderASymbolicLink(fromHost: Bool) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let manager = FileManager.default
    let nested = files.source.appendingPathComponent("nested", isDirectory: true)
    try manager.createDirectory(at: nested, withIntermediateDirectories: false)
    let contents = Data("目录链接里的文件".utf8)
    try contents.write(to: nested.appendingPathComponent("document.txt"))
    let alias = files.root.appendingPathComponent("source-link", isDirectory: true)
    try manager.createSymbolicLink(at: alias, withDestinationURL: files.source)

    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    let direction = pair.direction(fromHost: fromHost)
    direction.source.copyFiles([alias.appendingPathComponent("nested/document.txt")])
    try #require(await pair.driveFileTransfers {
        pair.completedFiles.count == 2 || !pair.skippedLinks.isEmpty || !pair.fileFailures.isEmpty
    })

    try #require(pair.skippedLinks.isEmpty)
    try #require(pair.fileFailures.isEmpty)
    let received = files.destination.appendingPathComponent("document.txt")
    #expect(direction.destination.items == [[.init(.fileURL, Data(received.absoluteString.utf8))]])
    #expect(try Data(contentsOf: received) == contents)
}

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopySkipsASelectedSymbolicLinkUnderALinkedDirectory() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let manager = FileManager.default
    let document = files.source.appendingPathComponent("document.txt")
    try Data("普通文件".utf8).write(to: document)
    let linkName = "document-link"
    try manager.createSymbolicLink(at: files.source.appendingPathComponent(linkName), withDestinationURL: document)
    let alias = files.root.appendingPathComponent("source-link", isDirectory: true)
    try manager.createSymbolicLink(at: alias, withDestinationURL: files.source)

    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.controllerClipboard.copyFiles([alias.appendingPathComponent(linkName)])
    try #require(await pair.driveFileTransfers {
        !pair.skippedLinks.isEmpty || !pair.fileFailures.isEmpty || !pair.completedFiles.isEmpty
    })

    #expect(pair.skippedLinks == [1])
    #expect(pair.fileFailures.isEmpty)
    #expect(pair.hostClipboard.items.isEmpty)
    #expect(files.receivedNames == [])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func finderCopyAboveTwoGiBWaitsForApproval(approve: Bool) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let threshold = 2 * 1024 * 1024 * 1024
    let exact = try files.sparseFile(named: "exact.bin", size: threshold)
    let folder = files.source.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let large = try files.sparseFile(named: "folder/large.bin", size: threshold + 1)
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: large)
    let decision = AsyncStream.makeStream(of: Bool.self)
    defer { decision.continuation.finish() }
    var prompts: [LargeFileConfirmation] = []
    let folderAdapter = LocalReceivingFolder(directory: files.destination, owner: .controller)
    let configuration = FileTransferConfiguration(receivingFolder: folderAdapter) {
        prompts.append($0)
        var wait = decision.stream.makeAsyncIterator()
        return await wait.next() ?? false
    }
    let pair = ClipboardPair(fileConfiguration: configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([exact])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { pair.hostChannel.controls.first?.type == .fileStart })
    #expect(prompts.isEmpty)
    let first = try #require(pair.hostChannel.controls.first)
    #expect(first.byteCount == threshold)
    pair.host.cancelFileTransfer(first.transferID)
    pair.deliver()

    pair.hostClipboard.copyFiles([folder])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { prompts.count == 1 })
    #expect(prompts.first?.fileName == "large.bin")
    #expect(prompts.first?.byteCount == threshold + 1)
    #expect(pair.hostChannel.sent.isEmpty)
    #expect(files.receivedNames == [])
    decision.continuation.yield(approve)
    try #require(await pair.waitFor { pair.skippedLinks == [1] })
    if approve {
        try #require(await pair.waitFor { pair.hostChannel.controls.first?.type == .fileStart })
        #expect(pair.hostChannel.controls.first?.byteCount == threshold + 1)
    } else {
        #expect(pair.hostChannel.sent.isEmpty)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopyUsesTheConfiguredConfirmationThreshold() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let threshold = 1024 * 1024
    let exact = try files.sparseFile(named: "exact.bin", size: threshold)
    let large = try files.sparseFile(named: "large.bin", size: threshold + 1)
    var prompts: [LargeFileConfirmation] = []
    let folderAdapter = LocalReceivingFolder(directory: files.destination, owner: .controller)
    let configuration = FileTransferConfiguration(receivingFolder: folderAdapter, confirmationThresholdBytes: threshold) {
        prompts.append($0)
        return false
    }
    #expect(configuration.confirmationThresholdBytes == threshold)
    let pair = ClipboardPair(fileConfiguration: configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([exact])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { pair.hostChannel.controls.first?.type == .fileStart })
    #expect(prompts.isEmpty)
    let first = try #require(pair.hostChannel.controls.first)
    pair.host.cancelFileTransfer(first.transferID)
    pair.deliver()

    pair.hostClipboard.copyFiles([large])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { prompts.count == 1 })
    #expect(prompts.first?.fileName == "large.bin")
    #expect(prompts.first?.thresholdBytes == threshold)
}

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopyStopsIfASourceAncestorBecomesALink() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let original = files.source.appendingPathComponent("nested", isDirectory: true)
    let moved = files.root.appendingPathComponent("moved-source", isDirectory: true)
    let size = 2 * 1024 * 1024 * 1024 + 1
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
    let source = try files.sparseFile(named: "nested/large.bin", size: size)
    let decision = AsyncStream.makeStream(of: Bool.self)
    defer { decision.continuation.finish() }
    var awaitingApproval = false
    let folderAdapter = LocalReceivingFolder(directory: files.destination, owner: .controller)
    let configuration = FileTransferConfiguration(receivingFolder: folderAdapter) { _ in
        awaitingApproval = true
        var wait = decision.stream.makeAsyncIterator()
        return await wait.next() ?? false
    }
    let pair = ClipboardPair(fileConfiguration: configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([source])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { awaitingApproval })
    try FileManager.default.moveItem(at: original, to: moved)
    try FileManager.default.createSymbolicLink(at: original, withDestinationURL: moved)
    decision.continuation.yield(true)

    try #require(await pair.waitFor {
        !pair.fileFailures.isEmpty || pair.hostChannel.sent.contains { $0.isBinary }
    })
    #expect(pair.fileFailures == [.fileTransferFailed])
    #expect(!pair.hostChannel.sent.contains { $0.isBinary })
    #expect(pair.controllerClipboard.items.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: files.destination.path).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
@MainActor func finderCopyDiscardsStagingIfTheNextSourceChangesSizeAndCanRetry() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let first = files.source.appendingPathComponent("first.bin")
    let second = files.source.appendingPathComponent("second.txt")
    let original = Data(repeating: 0x41, count: 3 * 1024 * 1024)
    try original.write(to: first)
    try Data("old".utf8).write(to: second)
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.controllerChannel.receive(try pair.collectCopy("保留此内容", from: .host))
    pair.deliver()
    let clipboardBefore = pair.controllerClipboard.items
    let changeCount = pair.controllerClipboard.changeCount
    pair.hostClipboard.copyFiles([first, second])

    // Hold the first credit so the second file cannot have been opened yet.
    try #require(await pair.waitFor {
        pair.host.checkClipboard()
        pair.hostChannel.drain(to: pair.controllerChannel)
        pair.controller.checkClipboard()
        return pair.controllerChannel.controls.contains { $0.type == .fileProgress }
    })
    let id = try #require(pair.controllerChannel.controls.first { $0.type == .fileProgress }?.transferID)
    let edited = Data("longer content".utf8)
    try edited.write(to: second)

    pair.controllerChannel.drain(to: pair.hostChannel)
    try #require(await pair.waitFor {
        pair.host.checkClipboard()
        return !pair.hostChannel.controls.isEmpty
    })
    let error = try #require(pair.hostChannel.controls.first)
    #expect(error.type == .fileError)
    #expect(error.transferID == id)
    #expect(error.reason == .sourceChanged)
    pair.hostChannel.drain(to: pair.controllerChannel)
    try #require(await pair.waitFor { files.receivedNames == [] })
    #expect(pair.fileFailures == [.sourceChanged, .sourceChanged])
    #expect(pair.completedFiles.isEmpty)
    #expect(!pair.controllerChannel.controls.contains { $0.type == .fileAck })
    #expect(pair.controllerClipboard.items == clipboardBefore)
    #expect(pair.controllerClipboard.changeCount == changeCount)

    pair.hostClipboard.copyFiles([first, second])
    try #require(await pair.driveFileTransfers { pair.completedFiles.count == 2 })
    let receivedFirst = files.destination.appendingPathComponent("first.bin")
    let receivedSecond = files.destination.appendingPathComponent("second.txt")
    #expect(try Data(contentsOf: receivedFirst) == original)
    #expect(try Data(contentsOf: receivedSecond) == edited)
    #expect(files.receivedNames == ["first.bin", "second.txt"])
    #expect(pair.controllerClipboard.items == [receivedFirst, receivedSecond].map {
        [.init(.fileURL, Data($0.absoluteString.utf8))]
    })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
@MainActor func finderCopyVerifiesFilesUnderALongSourcePrefix(selectFile: Bool, throughLinks: Bool) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    var parent = files.source
    if throughLinks {
        parent = files.root.appendingPathComponent("source-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: files.source)
    }
    let prefixLength = Int(PATH_MAX) - 150
    while parent.path.utf8.count < prefixLength {
        let length = min(200, prefixLength - parent.path.utf8.count)
        parent.appendPathComponent(String(repeating: "a", count: length), isDirectory: true)
    }
    let source = parent.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let directory = open(source.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(directory >= 0)
    defer { close(directory) }
    let nestedName = String(repeating: "b", count: 200)
    let nested = source.appendingPathComponent(nestedName, isDirectory: true)
    try #require(mkdirat(directory, nestedName, 0o700) == 0)
    defer { unlinkat(directory, nestedName, AT_REMOVEDIR) }
    let nestedDirectory = openat(directory, nestedName, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(nestedDirectory >= 0)
    let name = "document.txt"
    let nestedLink = "current"
    defer {
        unlinkat(nestedDirectory, name, 0)
        unlinkat(nestedDirectory, nestedLink, 0)
        close(nestedDirectory)
    }
    #expect(nested.path.utf8.count >= Int(PATH_MAX))
    let contents = Data("可读的文件".utf8)
    let original = files.source.appendingPathComponent("to-move")
    try contents.write(to: original)
    try #require(renameat(AT_FDCWD, original.path, nestedDirectory, name) == 0)

    let selection: URL
    if selectFile && throughLinks {
        try #require(symlinkat("../\(nestedName)", nestedDirectory, nestedLink) == 0)
        selection = nested.appendingPathComponent(nestedLink).appendingPathComponent(name)
    } else {
        selection = selectFile ? nested.appendingPathComponent(name) : source
    }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([selection])
    try #require(await pair.driveFileTransfers { pair.completedFiles.count == 2 || !pair.fileFailures.isEmpty })
    try #require(pair.fileFailures.isEmpty)
    let received = files.destination.appendingPathComponent(selectFile ? name : "folder", isDirectory: !selectFile)
    let receivedFile = selectFile ? received : received.appendingPathComponent(nestedName).appendingPathComponent(name)
    #expect(try Data(contentsOf: receivedFile) == contents)
    #expect(pair.controllerClipboard.items == [[.init(.fileURL, Data(received.absoluteString.utf8))]])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor func finderCopyFinishesIfTheSourceParentIsReplaced(
    copyingFolder: Bool
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let manager = FileManager.default
    let parent = files.source.appendingPathComponent("folder", isDirectory: true)
    let source = parent.appendingPathComponent("document.txt")
    let contents = Data("源文件未修改".utf8)
    try manager.createDirectory(at: parent, withIntermediateDirectories: false)
    try contents.write(to: source)
    let selected = copyingFolder ? parent : source
    var original = stat()
    try #require(lstat(source.path, &original) == 0)

    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([selected])
    try #require(await pair.waitFor {
        pair.host.checkClipboard()
        pair.hostChannel.drain(to: pair.controllerChannel)
        pair.controller.checkClipboard()
        return pair.controllerChannel.controls.contains { $0.type == .fileProgress }
    })
    try #require(pair.receivedFileBytes.last == contents.count)
    #expect(pair.controllerClipboard.items.isEmpty)

    let moved = files.root.appendingPathComponent("old-folder", isDirectory: true)
    try manager.moveItem(at: parent, to: moved)
    try manager.createDirectory(at: parent, withIntermediateDirectories: false)
    try manager.moveItem(at: moved.appendingPathComponent(source.lastPathComponent), to: source)
    var restored = stat()
    try #require(lstat(source.path, &restored) == 0)
    #expect(restored.st_ino == original.st_ino)
    #expect(restored.st_size == original.st_size)
    #expect(restored.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec)
    #expect(restored.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec)
    if copyingFolder {
        // The replacement permits lookup by name but cannot be listed.
        try #require(chmod(parent.path, 0o100) == 0)
    }
    defer { if copyingFolder { _ = chmod(parent.path, 0o700) } }

    try #require(await pair.driveFileTransfers { pair.completedFiles.count == 2 || !pair.fileFailures.isEmpty })
    try #require(pair.fileFailures.isEmpty)
    let received = files.destination.appendingPathComponent(selected.lastPathComponent, isDirectory: copyingFolder)
    let receivedFile = copyingFolder ? received.appendingPathComponent(source.lastPathComponent) : received
    #expect(try Data(contentsOf: receivedFile) == contents)
    #expect(files.receivedNames == [selected.lastPathComponent])
    #expect(pair.controllerClipboard.items == [[.init(.fileURL, Data(received.absoluteString.utf8))]])
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor func finderCopyRejectsALinkDuringFinalSourceCheck(
    replacingParent: Bool
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let manager = FileManager.default
    let parent = files.source.appendingPathComponent("folder", isDirectory: true)
    let source = parent.appendingPathComponent("document.txt")
    let contents = Data("原文件".utf8)
    try manager.createDirectory(at: parent, withIntermediateDirectories: false)
    try contents.write(to: source)

    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([source])
    try #require(await pair.waitFor {
        pair.host.checkClipboard()
        pair.hostChannel.drain(to: pair.controllerChannel)
        pair.controller.checkClipboard()
        return pair.controllerChannel.controls.contains { $0.type == .fileProgress }
    })
    try #require(pair.receivedFileBytes.last == contents.count)
    #expect(files.receivedNames?.isEmpty == false)

    let replaced = replacingParent ? parent : source
    let moved = files.root.appendingPathComponent("moved-source", isDirectory: replacingParent)
    try manager.moveItem(at: replaced, to: moved)
    try manager.createSymbolicLink(at: replaced, withDestinationURL: moved)

    try #require(await pair.driveFileTransfers {
        (pair.fileFailures.count == 2 && files.receivedNames == []) || !pair.completedFiles.isEmpty
    })
    #expect(pair.fileFailures == [.sourceChanged, .sourceChanged])
    #expect(pair.completedFiles.isEmpty)
    #expect(pair.controllerClipboard.items.isEmpty)
}

private enum SourceEdit: CaseIterable {
    case modificationTime, size, inode
}

@Test(.timeLimit(.minutes(1)), arguments: SourceEdit.allCases)
@MainActor private func finderCopyDiscardsStagingWhenSourceChanges(
    _ edit: SourceEdit
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let source = files.source.appendingPathComponent("edited.bin")
    let original = Data(repeating: 0x41, count: 3 * 1024 * 1024)
    let manager = FileManager.default
    let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
    try original.write(to: source)
    try manager.setAttributes([.modificationDate: initialDate], ofItemAtPath: source.path)
    let hostPresentation = TransferPresentation { _ in try await Task.sleep(for: .seconds(3600)) }
    let controllerPresentation = TransferPresentation { _ in try await Task.sleep(for: .seconds(3600)) }
    let pair = ClipboardPair(fileConfiguration: files.configuration, onFileEvent: { role, fileEvent in
        let presentation = role == .host ? hostPresentation : controllerPresentation
        presentation.receive(.file(fileEvent))
    })
    defer { pair.close() }
    pair.controllerChannel.receive(try pair.collectCopy("保留此内容", from: .host))
    pair.deliver()
    let clipboardBefore = pair.controllerClipboard.items
    let changeCount = pair.controllerClipboard.changeCount
    pair.hostClipboard.copyFiles([source])

    // Hold the first credit for an in-flight edit, or the last credit to exercise the pre-publish check.
    let editBeforeLastBatch = edit == .modificationTime
    try #require(await pair.waitFor {
        pair.host.checkClipboard()
        pair.hostChannel.drain(to: pair.controllerChannel)
        pair.controller.checkClipboard()
        if (editBeforeLastBatch || pair.receivedFileBytes.last == original.count),
           pair.controllerChannel.controls.contains(where: { $0.type == .fileProgress }) { return true }
        pair.controllerChannel.drain(to: pair.hostChannel)
        return false
    })
    let id = try #require(pair.controllerChannel.controls.first { $0.type == .fileProgress }?.transferID)
    if editBeforeLastBatch { #expect(pair.receivedFileBytes.last ?? 0 < original.count) }
    #expect(files.receivedNames?.isEmpty == false)
    #expect(pair.controllerClipboard.items == clipboardBefore)

    var replacement = original
    replacement[0] = 0x42
    switch edit {
    case .modificationTime:
        try replacement.write(to: source)
        try manager.setAttributes([.modificationDate: initialDate.addingTimeInterval(1)], ofItemAtPath: source.path)
    case .size:
        replacement.append(0x43)
        try replacement.write(to: source)
        try manager.setAttributes([.modificationDate: initialDate], ofItemAtPath: source.path)
    case .inode:
        let sibling = files.source.appendingPathComponent("replacement.bin")
        try replacement.write(to: sibling)
        try manager.setAttributes([.modificationDate: initialDate], ofItemAtPath: sibling.path)
        try manager.removeItem(at: source)
        try manager.moveItem(at: sibling, to: source)
    }

    pair.controllerChannel.drain(to: pair.hostChannel)
    try #require(await pair.waitFor {
        pair.host.checkClipboard()
        if !pair.hostChannel.controls.isEmpty { return true }
        pair.hostChannel.drain(to: pair.controllerChannel)
        pair.controller.checkClipboard()
        pair.controllerChannel.drain(to: pair.hostChannel)
        return !pair.hostChannel.controls.isEmpty
    })
    let terminal = try #require(pair.hostChannel.controls.first)
    try #require(terminal.type == .fileError)
    #expect(terminal.transferID == id)
    #expect(terminal.reason == .sourceChanged)
    pair.hostChannel.drain(to: pair.controllerChannel)
    try #require(await pair.waitFor { files.receivedNames == [] })
    #expect(pair.fileFailures == [.sourceChanged, .sourceChanged])
    #expect(pair.completedFiles.isEmpty)
    #expect(pair.cancelledFiles.isEmpty)
    #expect(!pair.controllerChannel.controls.contains { $0.type == .fileAck })
    #expect(pair.controllerClipboard.items == clipboardBefore)
    #expect(pair.controllerClipboard.changeCount == changeCount)
    #expect(hostPresentation.activeFiles.isEmpty)
    #expect(controllerPresentation.activeFiles.isEmpty)
    #expect(hostPresentation.notice == "文件在传输过程中被修改，已取消")
    #expect(controllerPresentation.notice == "文件在传输过程中被修改，已取消")

    pair.hostClipboard.copyFiles([source])
    try #require(await pair.driveFileTransfers { pair.completedFiles.count == 2 })
    let received = files.destination.appendingPathComponent("edited.bin")
    #expect(try Data(contentsOf: received) == replacement)
    #expect(files.receivedNames == ["edited.bin"])
    #expect(pair.controllerClipboard.items == [[.init(.fileURL, Data(received.absoluteString.utf8))]])
}

private enum InterruptedFileTransfer: CaseIterable {
    case senderCancel, receiverCancel, disconnect, disable, outOfOrder, duplicate
}

@Test(.timeLimit(.minutes(1)), arguments: InterruptedFileTransfer.allCases)
@MainActor private func interruptedFileCopyDiscardsStaging(
    _ interruption: InterruptedFileTransfer
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let source = try files.sparseFile(named: "sample.bin", size: 6 * 1024 * 1024)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path)
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([source])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { pair.hostChannel.controls.first?.type == .fileStart })
    let id = try #require(pair.hostChannel.controls.first?.transferID)
    try #require(await pair.driveFileTransfers {
        files.receivedNames?.isEmpty == false && pair.receivedFileBytes.count >= 2
    })
    #expect(pair.controllerClipboard.items.isEmpty)
    switch interruption {
    case .senderCancel:
        pair.host.cancelFileTransfer(id)
        pair.host.cancelFileTransfer(id)
    case .receiverCancel:
        pair.controller.cancelFileTransfer(id)
        pair.controller.cancelFileTransfer(id)
    case .disconnect:
        pair.close()
        pair.close()
    case .disable:
        pair.controller.setEnabled(false)
    case .outOfOrder, .duplicate:
        let chunk = TransferChunk(kind: .file, id: id, sequence: interruption == .duplicate ? 0 : 99,
                                  payload: Data(repeating: 0, count: TransferChunk.maximumPayloadSize))
        pair.controllerChannel.receive([(chunk.encode(), true), (chunk.encode(), true)])
    }
    try #require(await pair.driveFileTransfers { files.receivedNames == [] })
    #expect(pair.controllerClipboard.items.isEmpty)
    #expect(pair.completedFiles.isEmpty)
    switch interruption {
    case .outOfOrder, .duplicate:
        #expect(pair.fileFailures == [.invalidContent, .invalidContent])
        #expect(pair.cancelledFiles.isEmpty)
    case .senderCancel, .receiverCancel, .disconnect, .disable:
        #expect(pair.cancelledFiles == [id, id])
    }
    if interruption == .disable {
        pair.hostClipboard.copyFiles([source])
        for _ in 0..<10 {
            await Task.yield()
            pair.host.checkClipboard()
            pair.deliver()
        }
        #expect(pair.controllerClipboard.items.isEmpty)
        #expect(pair.sentFileBytes.filter { $0 == 0 }.count == 1)
    }
}

@Test(.timeLimit(.minutes(1)))
@MainActor func finderCopyPausesAtHighWaterAndWaitsForTheReceiverBeforeReadingFurther() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let source = try files.sparseFile(named: "sample.bin", size: 5 * 1024 * 1024)
    var now = ContinuousClock.now
    let pair = ClipboardPair(fileConfiguration: files.configuration, fileNow: { now })
    defer { pair.close() }
    pair.hostClipboard.copyFiles([source])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { pair.hostChannel.sent.contains { $0.isBinary } })
    let first = pair.hostChannel.sent.count
    pair.hostChannel.bufferedAmount = 512 * 1024
    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.count == first)
    pair.hostChannel.bufferedAmount = 256 * 1024
    pair.host.checkClipboard()
    #expect(pair.hostChannel.sent.count == first)
    pair.hostChannel.bufferedAmount = 128 * 1024

    for _ in 0..<20 { pair.host.checkClipboard() }
    let frames = pair.hostChannel.sent.filter(\.isBinary)
    #expect(frames.count == 32)
    #expect(frames.allSatisfy { $0.data.count == 64 * 1024 })
    #expect(pair.hostChannel.controls.map(\.type) == [.fileStart])
    #expect(pair.sentFileBytes == [0])
    #expect(pair.sentFileProgress.first?.remainingSeconds == nil)
    now = now.advanced(by: .seconds(2))

    try #require(await pair.driveFileTransfers { pair.controllerClipboard.items.count == 1 })
    #expect(pair.completedFiles.count == 2)
    #expect(pair.sentFileProgress.dropFirst().first?.remainingSeconds == 4)
    #expect(pair.sentFileProgress.last?.remainingSeconds == 0)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func fileControlRepliesWaitForLowWaterAndSurviveRejectedStarts(
    cancel: Bool
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let source = try files.sparseFile(named: "first.bin", size: 10)
    let next = try files.sparseFile(named: "next.bin", size: 20)
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.controllerClipboard.deferNextWrite = true
    pair.controllerChannel.bufferedAmount = 512 * 1024
    pair.hostClipboard.copyFiles([source])
    pair.host.checkClipboard()
    try #require(await pair.waitFor {
        pair.host.checkClipboard()
        pair.hostChannel.drain(to: pair.controllerChannel)
        return pair.receivedFileBytes.last == 10
    })
    let id = try #require(pair.sentFileProgress.first?.id)
    #expect(pair.controllerChannel.sent.isEmpty)
    pair.controllerChannel.bufferedAmount = 256 * 1024
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)
    pair.controllerChannel.bufferedAmount = 128 * 1024
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.controls.contains { $0.type == .fileProgress && $0.transferID == id })
    try #require(await pair.driveFileTransfers { pair.controllerClipboard.hasDeferredWrite })

    pair.controllerChannel.bufferedAmount = 512 * 1024
    pair.controllerChannel.rejectSends = true
    for _ in 0..<64 {
        let invalid = TransferControl(.fileStart, id: UUID(), byteCount: -1, manifestByteCount: 1, revision: 2)
        pair.controllerChannel.receive([(try JSONEncoder().encode(invalid), false)])
    }
    if cancel {
        pair.controller.cancelFileTransfer(id)
    }
    pair.controllerClipboard.completeDeferredWrite()
    #expect(pair.controllerChannel.sent.isEmpty)

    pair.controllerChannel.rejectSends = false
    pair.controllerChannel.bufferedAmount = 256 * 1024
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)
    pair.controllerChannel.bufferedAmount = 128 * 1024
    try #require(await pair.driveFileTransfers {
        (cancel ? pair.cancelledFiles : pair.completedFiles).filter { $0 == id }.count == 2
    })
    #expect((cancel ? pair.completedFiles : pair.cancelledFiles).isEmpty)

    pair.hostClipboard.copyFiles([next])
    let nextURL = files.destination.appendingPathComponent("next.bin")
    try #require(await pair.driveFileTransfers {
        pair.controllerClipboard.items == [[.init(.fileURL, Data(nextURL.absoluteString.utf8))]]
    })
    #expect(try Data(contentsOf: nextURL).count == 20)
}

@Test(.timeLimit(.minutes(1)))
@MainActor func finderCopyRecoversWhenThePreviousCompletionReplyDoesNotArrive() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let first = try files.sparseFile(named: "first.bin", size: 10)
    let next = try files.sparseFile(named: "next.bin", size: 20)
    let link = files.source.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: next)
    var now = ContinuousClock.now
    let pair = ClipboardPair(fileConfiguration: files.configuration, fileNow: { now })
    defer { pair.close() }
    pair.controllerClipboard.deferNextWrite = true
    pair.hostClipboard.copyFiles([first])
    try #require(await pair.driveFileTransfers { pair.controllerClipboard.hasDeferredWrite })

    let id = try #require(pair.sentFileProgress.first?.id)
    pair.controllerClipboard.completeDeferredWrite()
    let delayedReply = pair.controllerChannel.sent
    #expect(pair.controllerChannel.controls.contains { $0.type == .fileAck && $0.transferID == id })
    pair.controllerChannel.drain(to: TransferTestChannel())
    #expect(pair.completedFiles == [id])

    pair.hostClipboard.copyFiles([next, link])
    pair.host.checkClipboard()
    try #require(await pair.waitFor { pair.skippedLinks == [1] })
    #expect(pair.hostChannel.sent.isEmpty)
    now = now.advanced(by: .seconds(90))
    pair.host.checkClipboard()
    try #require(pair.fileFailures == [.fileTransferFailed])

    let nextURL = files.destination.appendingPathComponent("next.bin")
    try #require(await pair.driveFileTransfers {
        pair.controllerClipboard.items == [[.init(.fileURL, Data(nextURL.absoluteString.utf8))]]
    })
    #expect(try Data(contentsOf: nextURL).count == 20)
    pair.hostChannel.receive(delayedReply)
    #expect(pair.completedFiles.filter { $0 == id } == [id])
    #expect(pair.fileFailures == [.fileTransferFailed])
}

private enum FileClipboardDelivery: CaseIterable {
    case written, writeFailure, newerCopyDuringWrite, receiverCancelled, senderCancelled
    case senderCancelAfterAdmission, receiverCancelAfterAdmission

    var admitsBeforeCancel: Bool {
        self == .senderCancelAfterAdmission || self == .receiverCancelAfterAdmission
    }
}

@Test(.timeLimit(.minutes(1)), arguments: FileClipboardDelivery.allCases)
@MainActor private func fileTransferWaitsForClipboardDelivery(_ delivery: FileClipboardDelivery) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let source = try files.sparseFile(named: "sample.bin", size: 10)
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.controllerClipboard.deferNextWrite = !delivery.admitsBeforeCancel
    pair.controllerClipboard.deferNextAdmittedWrite = delivery.admitsBeforeCancel
    pair.controllerClipboard.failNextWrite = delivery == .writeFailure
    pair.hostClipboard.copyFiles([source])
    pair.host.checkClipboard()

    try #require(await pair.driveFileTransfers { pair.controllerClipboard.hasDeferredWrite })
    let id = try #require(pair.sentFileProgress.first?.id)
    #expect(pair.completedFiles.isEmpty)
    #expect(pair.controllerClipboard.items.isEmpty)
    #expect(FileManager.default.fileExists(atPath: files.destination.appendingPathComponent("sample.bin").path))

    switch delivery {
    case .senderCancelled, .senderCancelAfterAdmission: pair.host.cancelFileTransfer(id)
    case .receiverCancelled, .receiverCancelAfterAdmission: pair.controller.cancelFileTransfer(id)
    case .newerCopyDuringWrite: pair.controllerClipboard.copy("newer local copy")
    case .written, .writeFailure: break
    }
    pair.deliver()
    pair.controllerClipboard.completeDeferredWrite()
    pair.deliver()
    switch delivery {
    case .written, .senderCancelAfterAdmission, .receiverCancelAfterAdmission:
        #expect(pair.completedFiles == [id, id])
        #expect(pair.controllerClipboard.items.count == 1)
    case .writeFailure:
        #expect(pair.completedFiles.isEmpty)
        #expect(pair.fileFailures == [.clipboardWriteFailed, .clipboardWriteFailed])
        #expect(pair.controllerClipboard.items.isEmpty)
    case .receiverCancelled, .senderCancelled:
        #expect(pair.completedFiles.isEmpty)
        #expect(pair.cancelledFiles == [id, id])
        #expect(pair.controllerClipboard.items.isEmpty)
    case .newerCopyDuringWrite:
        #expect(pair.completedFiles.isEmpty)
        #expect(pair.cancelledFiles == [id, id])
        #expect(pair.controllerClipboard.text == "newer local copy")
    }
    #expect(files.receivedNames == ["sample.bin"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopyPreservesANewerLocalCopyMadeWhileReceiving() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let source = try files.sparseFile(named: "sample.bin", size: 10)
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([source])
    pair.host.checkClipboard()
    try #require(await pair.waitFor {
        pair.hostChannel.drain(to: pair.controllerChannel)
        return !pair.receivedFileBytes.isEmpty
    })

    pair.controllerClipboard.copy("newer local copy")
    pair.controller.checkClipboard()
    let id = try #require(pair.sentFileProgress.first?.id)
    try #require(await pair.driveFileTransfers { pair.cancelledFiles == [id, id] })
    #expect(pair.completedFiles.isEmpty)
    #expect(pair.controllerClipboard.text == "newer local copy")
    #expect(files.receivedNames == ["sample.bin"])
}

@Test(.timeLimit(.minutes(1)))
@MainActor func disablingClipboardSyncCancelsAnAdmittedFileWriteAndPreservesTheDrop() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let copy = try files.sparseFile(named: "copy.bin", size: 10)
    let drop = try files.sparseFile(named: "drop.bin", size: 20)
    let presentation = TransferPresentation { _ in try await Task.sleep(for: .seconds(3600)) }
    let pair = ClipboardPair(fileConfiguration: files.configuration, onFileEvent: { role, event in
        if role == .controller { presentation.receive(.file(event)) }
    })
    defer { pair.close() }

    pair.controllerClipboard.deferNextAdmittedWrite = true
    pair.hostClipboard.copyFiles([copy])
    try #require(await pair.driveFileTransfers { pair.controllerClipboard.hasDeferredWrite })
    let copyID = try #require(presentation.activeFiles.first?.id)
    let clipboardBefore = pair.controllerClipboard.items
    let changeCount = pair.controllerClipboard.changeCount

    try #require(pair.controller.sendFileDrop([drop]))
    try #require(await pair.waitFor { pair.controllerChannel.controls.contains { $0.destination == .finder } })
    let dropID = try #require(pair.controllerChannel.controls.first { $0.destination == .finder }?.transferID)
    #expect(presentation.activeFiles.map(\.id) == [copyID, dropID])

    pair.controller.setEnabled(false)
    #expect(pair.cancelledFiles == [copyID])
    #expect(presentation.activeFiles.map(\.id) == [dropID])
    pair.deliver()
    #expect(pair.syncStatus == .disabled)

    pair.controllerClipboard.completeDeferredWrite()
    pair.deliver()
    #expect(pair.cancelledFiles == [copyID, copyID])
    #expect(pair.completedFiles.isEmpty)
    #expect(presentation.activeFiles.map(\.id) == [dropID])
    #expect(pair.controllerClipboard.items == clipboardBefore)
    #expect(pair.controllerClipboard.changeCount == changeCount)

    try #require(await pair.driveFileTransfers { pair.completedFiles == [dropID, dropID] })
    #expect(presentation.activeFiles.isEmpty)
    #expect(files.receivedNames == ["copy.bin", "drop.bin"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func disablingClipboardSyncCancelsAFileCopyAwaitingApproval() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let copy = try files.sparseFile(named: "large.bin", size: 2 * 1024 * 1024 * 1024 + 1)
    let drop = try files.sparseFile(named: "drop.bin", size: 20)
    let decision = AsyncStream.makeStream(of: Bool.self)
    defer { decision.continuation.finish() }
    var awaitingApproval = false
    var approvalCancelled = false
    let configuration = FileTransferConfiguration(receivingFolder: files.configuration.receivingFolder) { _ in
        awaitingApproval = true
        var replies = decision.stream.makeAsyncIterator()
        let approved = await replies.next() ?? false
        approvalCancelled = Task.isCancelled
        return approved
    }
    let pair = ClipboardPair(fileConfiguration: configuration)
    defer { pair.close() }
    pair.controllerClipboard.copyFiles([copy])
    pair.controller.checkClipboard()
    try #require(await pair.waitFor { awaitingApproval })
    try #require(pair.controller.sendFileDrop([drop]))
    #expect(pair.controllerChannel.controls.isEmpty)

    pair.controller.setEnabled(false)
    #expect(pair.cancelledFiles.count == 1)
    try #require(await pair.waitFor { approvalCancelled })
    decision.continuation.yield(true)
    try #require(await pair.driveFileTransfers { pair.completedFiles.count == 2 })
    #expect(pair.cancelledFiles.count == 1)
    let dropID = try #require(pair.sentFileProgress.first?.id)
    #expect(pair.completedFiles == [dropID, dropID])
    #expect(pair.cancelledFiles != [dropID])
    #expect(pair.hostClipboard.items.isEmpty)
    #expect(files.receivedNames == ["drop.bin"])
}

@Test @MainActor func oversizedFileManifestIsRejectedBeforeCreditingTheSender() throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    let id = UUID()
    let start = TransferControl(.fileStart, id: id, byteCount: 0, manifestByteCount: 16 * 1024 * 1024 + 1, revision: 1)
    pair.controllerChannel.receive([(try JSONEncoder().encode(start), false)])
    #expect(pair.controllerChannel.controls.first?.reason == .invalidContent)
    #expect(files.receivedNames == [])
}

@Test @MainActor func clipboardRecoversAfterBackpressuredErrors() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    pair.controllerChannel.bufferedAmount = 512 * 1024
    for _ in 0..<100 {
        let invalid = TransferControl(.start, id: UUID(), contentType: "text/plain", byteCount: -1, revision: 1)
        pair.controllerChannel.receive([(try JSONEncoder().encode(invalid), false)])
    }
    #expect(pair.controllerChannel.sent.isEmpty)
    pair.controllerChannel.bufferedAmount = 128 * 1024
    pair.controllerClipboard.copy("next clipboard copy")
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.controls.contains { $0.reason == .invalidContent })
    pair.deliver()
    #expect(pair.hostClipboard.text == "next clipboard copy")
}

@Test @MainActor func clipboardAcknowledgesSuccessfulWritesAfterBackpressure() throws {
    let pair = ClipboardPair()
    defer { pair.close() }
    let first = try pair.collectCopy("first copy", from: .host)
    let next = try pair.collectCopy("next copy", from: .host)
    let expected = try [first, next].map { packets in
        let start = try #require(packets.first)
        return try JSONDecoder().decode(TransferControl.self, from: start.data).transferID
    }
    pair.controllerChannel.bufferedAmount = 512 * 1024
    pair.controllerChannel.receive(first)
    #expect(pair.controllerClipboard.text == "first copy")
    pair.controllerChannel.receive(next)
    #expect(pair.controllerChannel.sent.isEmpty)
    pair.controllerChannel.bufferedAmount = 256 * 1024
    pair.controller.checkClipboard()
    #expect(pair.controllerChannel.sent.isEmpty)

    pair.controllerChannel.bufferedAmount = 128 * 1024
    pair.controller.checkClipboard()
    #expect(pair.controllerClipboard.text == "next copy")
    #expect(pair.controllerChannel.controls.filter { $0.type == .ack }.map(\.transferID) == expected)
}

@Test(arguments: [false, true]) @MainActor func malformedFileChunkLeavesConcurrentClipboardCopyIntact(
    oversized: Bool
) throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }

    let clipboard = try pair.collectCopy("unrelated clipboard copy", from: .host)
    let clipboardStart = try #require(clipboard.first)
    let fileID = try JSONDecoder().decode(TransferControl.self, from: clipboardStart.data).transferID
    let start = TransferControl(.fileStart, id: fileID, byteCount: 0, manifestByteCount: 1, revision: 2)
    pair.controllerChannel.receive([clipboardStart, (try JSONEncoder().encode(start), false)])
    let payload = oversized ? Data(count: TransferChunk.maximumPayloadSize + 1) : Data()
    let malformed = TransferChunk(kind: .file, id: fileID, sequence: 0, payload: payload)
    pair.controllerChannel.receive([(malformed.encode(), true)])
    pair.controllerChannel.receive(Array(clipboard.dropFirst()))

    #expect(pair.controllerClipboard.text == "unrelated clipboard copy")
    let errors = pair.controllerChannel.controls.filter { $0.type == .fileError }
    #expect(errors.map(\.transferID) == [fileID])
    #expect(errors.map(\.reason) == [.invalidContent])
    #expect(files.receivedNames == [])
}

@Test(.timeLimit(.minutes(1)))
@MainActor func clipboardAndFileTransfersCompleteIndependentlyWithTheSameID() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }

    let directory = protocolFixtureRoot.appending(path: "transfer")
    let clipboardStart = try Data(contentsOf: directory.appending(path: "start.json"))
    let fileStart = try Data(contentsOf: directory.appending(path: "file-start.json"))
    let id = try JSONDecoder().decode(TransferControl.self, from: fileStart).transferID
    let clipboardChunk = try transferChunkFixture(named: "chunk")
    let fileChunk = try transferChunkFixture(named: "file-chunk")
    var unknownChunk = fileChunk
    unknownChunk[0] = 0xFF
    let clipboardEnd = try Data(contentsOf: directory.appending(path: "end.json"))
    let fileEnd = try Data(contentsOf: directory.appending(path: "file-end.json"))

    pair.controllerChannel.receive([(clipboardStart, false), (fileStart, false)])
    try #require(pair.receivedFileBytes == [0])
    pair.controllerChannel.receive([(unknownChunk, true), (fileChunk, true), (clipboardChunk, true), (clipboardEnd, false)])
    #expect(pair.controllerClipboard.text == "你好")
    try #require(await pair.waitFor {
        pair.controllerChannel.controls.contains { $0.type == .fileProgress && $0.transferID == id }
    })
    pair.controllerChannel.receive([(fileEnd, false)])
    try #require(await pair.waitFor { pair.completedFiles == [id] })

    let folder = files.destination.appendingPathComponent("资料", isDirectory: true)
    let empty = files.destination.appendingPathComponent("empty.sh")
    #expect(try Data(contentsOf: folder.appendingPathComponent("note.txt")) == Data("你好".utf8))
    #expect(try Data(contentsOf: empty).isEmpty)
    #expect(pair.controllerClipboard.items == [folder, empty].map {
        [.init(.fileURL, Data($0.absoluteString.utf8))]
    })
    #expect(pair.controllerChannel.controls.map(\.type.rawValue) == ["ack", "fileProgress", "fileAck"])
    #expect(pair.controllerChannel.controls.map(\.transferID) == [id, id, id])
}

@Test @MainActor func fileStartRequiresUTF8ControlJSON() throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }

    let url = protocolFixtureRoot.appending(path: "transfer/file-start.json")
    let text = try String(contentsOf: url, encoding: .utf8)
    let utf16 = try #require(text.data(using: .utf16LittleEndian))
    pair.controllerChannel.receive([(utf16, false)])
    #expect(pair.receivedFileBytes.isEmpty)
    pair.controllerChannel.receive([(Data(text.utf8), false)])
    #expect(pair.receivedFileBytes == [0])
}

// Each disk write starts and reports back on the main actor, which the other @MainActor tests in this process share.
// On a loaded Mac that queue held back the first write for over 6 s, so the test waits for each reply rather than for
// a deadline; the time limit only ends a transfer that never replies (DKS-591).
@Test(.timeLimit(.minutes(1))) @MainActor
func folderCopyAcceptsALargeManifestAndRenamesConflictingChildren() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    let lowerExists = files.source.appendingPathComponent("a.txt")
    let upperExists = files.source.appendingPathComponent("A.txt")
    try Data().write(to: lowerExists)
    let caseInsensitive = FileManager.default.fileExists(atPath: upperExists.path)
    let upperName = caseInsensitive ? "A.txt" : "a (2).txt"
    let id = UUID()
    let entries = """
    [
        {"root":0,"path":["folder"]},
        {"root":0,"path":["folder","a.txt"],"byteCount":1},
        {"root":0,"path":["folder","\(upperName)"],"byteCount":1}
    ]
    """
    var payload = Data(repeating: 32, count: 4 * 1024 * 1024)
    payload.append(contentsOf: entries.utf8)
    let start = TransferControl(.fileStart, id: id, byteCount: 2, manifestByteCount: payload.count, revision: 1)
    payload.append(contentsOf: [1, 2])
    let replies = AsyncStream.makeStream(of: TransferControl.self)
    pair.controllerChannel.onSend = { packet in
        if !packet.isBinary, let control = try? JSONDecoder().decode(TransferControl.self, from: packet.data),
           control.transferID == id {
            replies.continuation.yield(control)
        }
    }
    // Ends with nil when the time limit cancels the test.
    var reply = replies.stream.makeAsyncIterator()
    pair.controllerChannel.receive([(try JSONEncoder().encode(start), false)])

    var position = 0
    var sequence = 0
    while position < payload.count {
        let end = min(position + TransferChunk.maximumPayloadSize, payload.count)
        let frame = TransferChunk(kind: .file, id: id, sequence: UInt32(sequence), payload: payload[position..<end])
        pair.controllerChannel.receive([(frame.encode(), true)])
        position = end
        sequence += 1
        if sequence.isMultiple(of: 32) || position == payload.count {
            let credit = await reply.next()
            try #require(credit?.type == .fileProgress)
            #expect(credit?.nextSequence == sequence)
        }
    }
    pair.controllerChannel.receive([(try JSONEncoder().encode(TransferControl(.fileEnd, id: id)), false)])
    // The receiver acknowledges only after the published folder is on the clipboard.
    let ack = await reply.next()
    try #require(ack?.type == .fileAck)
    #expect(pair.controllerClipboard.items.count == 1)
    let published = files.destination.appendingPathComponent("folder", isDirectory: true)
    #expect(try Data(contentsOf: published.appendingPathComponent("a.txt")) == Data([1]))
    let renamed = caseInsensitive ? "A (2).txt" : upperName
    #expect(try Data(contentsOf: published.appendingPathComponent(renamed)) == Data([2]))
}

@Test(.timeLimit(.minutes(1)), arguments: [Device.Role.host, .controller], [true, false])
@MainActor func finderCopyPreservesCompletedDirectoriesWithStagingNames(
    role: Device.Role, usesReservedName: Bool
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let otherRole: Device.Role = role == .host ? .controller : .host
    let name = usesReservedName
        ? ".远程桌面-传输中-\(otherRole.rawValue)-\(UUID())"
        : ".transfer-\(role.rawValue)-\(UUID())"
    let source = files.source.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    let bytes = Data([1, 2, 3])
    try bytes.write(to: source.appendingPathComponent("complete.bin"))
    let receiver = LocalReceivingFolder(directory: files.destination, owner: role)
    let pair = ClipboardPair(fileConfiguration: FileTransferConfiguration(receivingFolder: receiver))
    defer { pair.close() }

    pair.hostClipboard.copyFiles([source])
    try #require(await pair.driveFileTransfers { pair.completedFiles.count == 2 })
    receiver.discardStaleTransfers()
    LocalReceivingFolder(directory: files.destination, owner: otherRole).discardStaleTransfers()

    let publishedName = usesReservedName ? name + " (2)" : name
    let published = files.destination.appendingPathComponent(publishedName, isDirectory: true)
    #expect(files.receivedNames == [publishedName])
    #expect(try Data(contentsOf: published.appendingPathComponent("complete.bin")) == bytes)
    #expect(pair.controllerClipboard.items == [[.init(.fileURL, Data(published.absoluteString.utf8))]])
}

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopyTransfersMoreThan256Files() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let selection = try (0...256).map { try files.sparseFile(named: "file-\($0)", size: 0) }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles(selection)
    pair.host.checkClipboard()
    try #require(await pair.driveFileTransfers { pair.controllerClipboard.items.count == selection.count })
    #expect(pair.controllerClipboard.items == selection.map {
        let url = files.destination.appendingPathComponent($0.lastPathComponent)
        return [.init(.fileURL, Data(url.absoluteString.utf8))]
    })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func fileTransferReportsAPublishFailureAndDiscardsStaging(
    afterFirstMove: Bool
) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let source = files.source.appendingPathComponent("sample.bin")
    let contents = Data([1, 2, 3])
    try contents.write(to: source)
    let second = try files.sparseFile(named: "other.bin", size: 10)
    let configuration = FileTransferConfiguration(receivingFolder:
        FailingReceivingFolder(directory: files.destination, afterFirstMove: afterFirstMove))
    let pair = ClipboardPair(fileConfiguration: configuration)
    defer { pair.close() }
    pair.hostClipboard.copyFiles([source, second])
    pair.host.checkClipboard()

    try #require(await pair.driveFileTransfers {
        pair.fileFailures.count == 2 && files.receivedNames?.isSubset(of: ["sample.bin"]) == true
    })
    #expect(pair.fileFailures == [.fileTransferFailed, .fileTransferFailed])
    #expect(pair.completedFiles.isEmpty)
    #expect(pair.controllerClipboard.items.isEmpty)
    if afterFirstMove {
        #expect(files.receivedNames == ["sample.bin"])
        #expect(try Data(contentsOf: files.destination.appendingPathComponent("sample.bin")) == contents)
    } else {
        #expect(files.receivedNames == [])
    }
}

private struct FailingReceivingFolder: FileReceivingFolder {
    private let receivingFolder: LocalReceivingFolder

    private let afterFirstMove: Bool

    init(directory: URL, afterFirstMove: Bool) {
        receivingFolder = LocalReceivingFolder(directory: directory, owner: .controller)
        self.afterFirstMove = afterFirstMove
    }

    func makeStagingDirectory() throws -> URL { try receivingFolder.makeStagingDirectory() }
    func publish(_ roots: [StagedFile], from staging: URL) throws -> [URL] {
        guard afterFirstMove, let last = roots.last else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: last.url)
        return try receivingFolder.publish(roots, from: staging)
    }
    func discard(_ staging: URL) { receivingFolder.discard(staging) }
    func discardStaleTransfers() { receivingFolder.discardStaleTransfers() }
}

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopyRejectsAPathThatEscapesTheStagingDirectory() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    let id = UUID()
    let manifest = Data(#"[{"root":0,"path":[".."]},{"root":0,"path":["..","outside"],"byteCount":0}]"#.utf8)
    let start = TransferControl(.fileStart, id: id, byteCount: 0, manifestByteCount: manifest.count, revision: 1)
    let chunk = TransferChunk(kind: .file, id: id, sequence: 0, payload: manifest)
    pair.controllerChannel.receive([(try JSONEncoder().encode(start), false), (chunk.encode(), true)])
    try #require(await pair.waitFor { pair.controllerChannel.controls.first?.reason == .invalidContent })
    #expect(files.receivedNames == [])
    #expect(pair.controllerClipboard.items.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: files.root.appendingPathComponent("outside").path))
}

@Test(.timeLimit(.minutes(1)), arguments: [
    #"{"root":1,"path":["directory"],"executable":true}"#,
    #"{"root":1,"path":["directory"],"executable":false}"#,
    #"{"root":1,"path":["file"],"byteCount":0,"executable":null}"#,
    #"{"root":1,"path":["file"],"byteCount":0,"executable":"true"}"#,
])
@MainActor func finderCopyRejectsInvalidExecutableFieldsBeforeStaging(entry: String) async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let occupied = files.destination.appending(path: "occupied")
    try Data().write(to: occupied)
    let configuration = FileTransferConfiguration(
        receivingFolder: LocalReceivingFolder(directory: occupied, owner: .controller)
    )
    let pair = ClipboardPair(fileConfiguration: configuration)
    defer { pair.close() }

    let id = UUID()
    let first = #"{"root":0,"path":["script"],"byteCount":0,"executable":true}"#
    let manifest = Data("[\(first),\(entry)]".utf8)
    let start = TransferControl(.fileStart, id: id, byteCount: 0, manifestByteCount: manifest.count, revision: 1)
    let chunk = TransferChunk(kind: .file, id: id, sequence: 0, payload: manifest)
    pair.controllerChannel.receive([(try JSONEncoder().encode(start), false), (chunk.encode(), true)])

    try #require(await pair.waitFor { !pair.controllerChannel.controls.isEmpty })
    // Attempting to start staging in the occupied path would report fileTransferFailed.
    #expect(pair.controllerChannel.controls.map(\.reason) == [.invalidContent])
    #expect(pair.controllerClipboard.items.isEmpty)
}

private struct TransferDirectories {
    let root: URL
    let source: URL
    let destination: URL

    init() throws {
        root = protocolFixtureRoot.deletingLastPathComponent().appending(path: ".cache/file-transfer-tests/\(UUID())")
        source = root.appendingPathComponent("source", isDirectory: true)
        destination = root.appendingPathComponent("receiving-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    }

    var configuration: FileTransferConfiguration {
        FileTransferConfiguration(receivingFolder: LocalReceivingFolder(directory: destination, owner: .controller))
    }

    var receivedNames: Set<String>? {
        try? Set(FileManager.default.contentsOfDirectory(atPath: destination.path))
    }

    func sparseFile(named name: String, size: Int) throws -> URL {
        let url = source.appendingPathComponent(name)
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: UInt64(size))
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: [
    ("start", "start"),
    ("start-mixed", "start"),
    ("file-start", "fileStart"),
    ("file-drop-start", "fileStart"),
    ("file-progress", "fileProgress"),
    ("file-end", "fileEnd"),
    ("file-cancel", "fileCancel"),
    ("file-ack", "fileAck"),
    ("error-file-transfer-failed", "fileError"),
    ("error-source-changed", "fileError"),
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
    if fixture == "file-drop-start" {
        #expect(decoded.destination == .finder)
        #expect(decoded.revision == nil)
    }
    if fixture == "error-source-changed" { #expect(decoded.reason == .sourceChanged) }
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

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopyReceivesSharedFileManifestFixtureOnce() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }

    let directory = protocolFixtureRoot.appending(path: "transfer")
    let start = try Data(contentsOf: directory.appending(path: "file-start.json"))
    let control = try JSONDecoder().decode(TransferControl.self, from: start)
    let note = Data("你好".utf8)
    let chunk = try transferChunkFixture(named: "file-chunk")
    let end = try Data(contentsOf: directory.appending(path: "file-end.json"))
    pair.controllerChannel.receive([(start, false), (chunk, true)])
    try #require(await pair.waitFor {
        pair.controllerChannel.controls.contains { $0.type == .fileProgress && $0.nextSequence == 1 }
    })
    pair.controllerChannel.receive([(end, false)])
    try #require(await pair.waitFor { pair.completedFiles == [control.transferID] })

    let folder = files.destination.appendingPathComponent("资料", isDirectory: true)
    let empty = files.destination.appendingPathComponent("empty.sh")
    let receivedNote = folder.appendingPathComponent("note.txt")
    #expect(try Data(contentsOf: receivedNote) == note)
    #expect(try Data(contentsOf: empty).isEmpty)
    let manager = FileManager.default
    let noteMode = try #require(manager.attributesOfItem(atPath: receivedNote.path)[.posixPermissions] as? Int)
    let emptyMode = try #require(manager.attributesOfItem(atPath: empty.path)[.posixPermissions] as? Int)
    #expect(noteMode & 0o7111 == 0)
    #expect(emptyMode == (noteMode | 0o100))
    #expect(pair.controllerClipboard.items == [folder, empty].map {
        [.init(.fileURL, Data($0.absoluteString.utf8))]
    })

    let receivedBytes = pair.receivedFileBytes
    pair.controllerChannel.receive([(chunk, true), (end, false), (start, false), (chunk, true), (end, false)])
    #expect(pair.receivedFileBytes == receivedBytes)
    #expect(pair.completedFiles == [control.transferID])
    #expect(pair.cancelledFiles.isEmpty)
    #expect(pair.fileFailures.isEmpty)
    #expect(pair.controllerChannel.controls.map(\.type) == [.fileProgress, .fileAck])
    #expect(files.receivedNames == ["资料", "empty.sh"])
}

@Test(.timeLimit(.minutes(1))) @MainActor func finderCopyFromLegacyManifestKeepsFilesNonExecutable() async throws {
    let files = try TransferDirectories()
    defer { files.remove() }
    let pair = ClipboardPair(fileConfiguration: files.configuration)
    defer { pair.close() }
    let id = UUID()
    let contents = Data("hello".utf8)
    let manifest = Data(#"[{"root":0,"path":["legacy.txt"],"byteCount":5}]"#.utf8)
    let start = TransferControl(.fileStart, id: id, byteCount: contents.count, manifestByteCount: manifest.count, revision: 1)
    let encoder = JSONEncoder()
    let chunk = TransferChunk(kind: .file, id: id, sequence: 0, payload: manifest + contents)
    pair.controllerChannel.receive([(try encoder.encode(start), false), (chunk.encode(), true)])
    try #require(await pair.waitFor { pair.controllerChannel.controls.first?.type == .fileProgress })
    let end = TransferControl(.fileEnd, id: id)
    pair.controllerChannel.receive([(try encoder.encode(end), false)])
    try #require(await pair.waitFor { pair.completedFiles == [id] })

    let received = files.destination.appending(path: "legacy.txt")
    let mode = try #require(FileManager.default.attributesOfItem(atPath: received.path)[.posixPermissions] as? Int)
    #expect(mode & 0o7111 == 0)
    #expect(try Data(contentsOf: received) == contents)
    #expect(pair.controllerClipboard.items == [[.init(.fileURL, Data(received.absoluteString.utf8))]])
}

private func transferChunkFixture(named name: String) throws -> Data {
    let url = protocolFixtureRoot.appending(path: "transfer/\(name).hex")
    let hex = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    var packet = Data()
    var remaining = hex[...]
    while !remaining.isEmpty {
        packet.append(try #require(UInt8(remaining.prefix(2), radix: 16)))
        remaining = remaining.dropFirst(2)
    }
    return packet
}

@Test(arguments: ["chunk", "file-chunk"])
func transferBinaryFixtureRoundTrip(fixture: String) throws {
    let packet = try transferChunkFixture(named: fixture)
    let chunk = try #require(TransferChunk(packet: packet))
    #expect(chunk.id.uuidString == "01234567-89AB-4CDE-8FAB-0123456789AB")
    #expect(chunk.sequence == 0)
    let isFile = fixture == "file-chunk"
    #expect(chunk.kind == (isFile ? .file : .clipboard))
    let note = Data("你好".utf8)
    if isFile {
        let url = protocolFixtureRoot.appending(path: "transfer/file-manifest.json")
        let manifest = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(chunk.payload == Data(manifest.utf8) + note)
    } else {
        #expect(chunk.payload == note)
    }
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
        var files: [FileTransferEvent] = []
        var hostFailures: [TransferControl.Failure] = []
        var controllerFailures: [TransferControl.Failure] = []
        var syncStatus: ClipboardSyncStatus = .unavailable
        var onSyncStatus: ((ClipboardSyncStatus) -> Void)?
    }

    private let events = Events()
    var completedFiles: [UUID] {
        events.files.compactMap { if case let .completed(id) = $0 { id } else { nil } }
    }
    var cancelledFiles: [UUID] {
        events.files.compactMap { if case let .cancelled(id) = $0 { id } else { nil } }
    }
    var skippedLinks: [Int] {
        events.files.compactMap { if case let .skippedLinks(count) = $0 { count } else { nil } }
    }
    var fileFailures: [TransferControl.Failure] {
        events.files.compactMap { if case let .failed(_, reason) = $0 { reason } else { nil } }
    }
    var sentFileBytes: [Int] { sentFileProgress.map(\.transferredBytes) }
    var receivedFileBytes: [Int] { fileProgress(receiving: true).map(\.transferredBytes) }
    var sentFileProgress: [FileTransferProgress] { fileProgress(receiving: false) }
    private func fileProgress(receiving: Bool) -> [FileTransferProgress] {
        events.files.compactMap {
            if case let .progress(progress) = $0, progress.receiving == receiving { progress } else { nil }
        }
    }
    var hostFailures: [TransferControl.Failure] { events.hostFailures }
    var controllerFailures: [TransferControl.Failure] { events.controllerFailures }
    var oversizeNoticeCount: Int { events.oversizeCount }
    var syncStatus: ClipboardSyncStatus { events.syncStatus }
    var onSyncStatus: ((ClipboardSyncStatus) -> Void)? {
        get { events.onSyncStatus }
        set { events.onSyncStatus = newValue }
    }

    init(
        controllerAdapter: (any Clipboard)? = nil, fileConfiguration: FileTransferConfiguration? = nil,
        fileNow: @escaping () -> ContinuousClock.Instant = { .now },
        onFileEvent: ((ClipboardTransfer.Role, FileTransferEvent) -> Void)? = nil
    ) {
        let sleep: TransferSleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        host = ClipboardTransfer(clipboard: hostClipboard, channel: hostChannel, role: .host,
                                 sleep: sleep, files: fileConfiguration, fileNow: fileNow) { [events] event in
            if case let .failure(reason) = event { events.hostFailures.append(reason) }
            if case let .file(fileEvent) = event {
                events.files.append(fileEvent)
                onFileEvent?(.host, fileEvent)
            }
        }
        controller = ClipboardTransfer(clipboard: controllerAdapter ?? controllerClipboard, channel: controllerChannel,
                                       role: .controller, sleep: sleep, files: fileConfiguration, fileNow: fileNow
        ) { [events] event in
            switch event {
            case .clipboardTooLarge: events.oversizeCount += 1
            case let .statusChanged(status):
                events.syncStatus = status
                events.onSyncStatus?(status)
            case .clipboardTooManyItems: break
            case let .failure(reason): events.controllerFailures.append(reason)
            case let .file(fileEvent):
                events.files.append(fileEvent)
                onFileEvent?(.controller, fileEvent)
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

    /// Checks `condition` on every turn of the main actor until it holds. That actor is shared by the other
    /// @MainActor tests in this process, and on a loaded Mac a single 2 ms sleep on it took over 7 s, so there is no
    /// deadline: the test's own time limit ends a wait that never finishes (DKS-591).
    func waitFor(_ condition: () -> Bool) async -> Bool {
        guard Test.current?.timeLimit != nil else {
            Issue.record("A test that waits needs a .timeLimit trait")
            return false
        }
        while !condition() {
            do {
                try await Task.sleep(for: .milliseconds(2))
            } catch {
                break
            }
        }
        return condition()
    }

    func driveFileTransfers(_ done: () -> Bool) async -> Bool {
        await waitFor {
            host.checkClipboard()
            controller.checkClipboard()
            deliver()
            return done()
        }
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
        { [self] source, claimCommit in
            guard claimCommit() else { return .changed }
            return duringAccess {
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
    var failNextWrite = false
    var deferNextWrite = false
    var deferNextAdmittedWrite = false
    var nextSnapshot: ClipboardSnapshot?
    private var deferredRead: (() -> Void)?
    private var deferredObservation: (() -> Void)?
    private var deferredWrite: (() -> Void)?
    var hasDeferredWrite: Bool { deferredWrite != nil }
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
            if self.failNextWrite {
                self.failNextWrite = false
                completion(.failed)
                return
            }
            let commit = { [weak self] in
                guard let self else { return }
                self.hasAdmittedWrite = false
                guard operation.claimWriteCommit() else {
                    completion(.changed)
                    return
                }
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

    func copyFiles(_ urls: [URL]) {
        copy(urls.map { [ClipboardRepresentation(.fileURL, Data($0.absoluteString.utf8))] })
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
    var onSend: ((Packet) -> Void)?
    var bufferedAmount: UInt64?
    private(set) var sent: [Packet] = []
    var rejectSends = false
    var rejectNextBinarySend = false
    var rejectNextErrorSend = false

    func open() {
        bufferedAmount = 0
        onTransfer?(.opened)
    }

    func close() {
        bufferedAmount = nil
        onTransfer?(.closed)
    }

    func sendTransfer(_ data: Data, isBinary: Bool) -> Bool {
        guard bufferedAmount != nil, !rejectSends else { return false }
        if isBinary, rejectNextBinarySend {
            rejectNextBinarySend = false
            return false
        }
        if !isBinary, rejectNextErrorSend,
           (try? JSONDecoder().decode(TransferControl.self, from: data))?.type == .error {
            rejectNextErrorSend = false
            return false
        }
        sent.append((data, isBinary))
        onSend?((data, isBinary))
        return true
    }

    var controls: [TransferControl] {
        sent.compactMap { $0.isBinary ? nil : try? JSONDecoder().decode(TransferControl.self, from: $0.data) }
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
