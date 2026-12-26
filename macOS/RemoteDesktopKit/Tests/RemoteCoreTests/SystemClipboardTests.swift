import AppKit
import Foundation
import Synchronization
import Testing
@testable import RemoteCore

@Test(arguments: [true, false])
@MainActor func systemClipboardPreparesAllFormatsBeforeUpdatingSharedContents(rejectHTML: Bool) async {
    let original: ClipboardContents = [[ClipboardRepresentation(.plainText, Data("原有内容".utf8))]]
    let incoming: ClipboardContents = [
        [ClipboardRepresentation(.plainText, Data("新内容".utf8)),
         ClipboardRepresentation(.html, Data("<b>新内容</b>".utf8))],
        [ClipboardRepresentation(.png, Data([0x89, 0x50, 0x4E, 0x47]))],
    ]
    let board = RecordingPasteboard(contents: original)
    let clipboard = SystemClipboard(makePasteboard: { board }, setData: { item, data, type in
        board.recordPreparation()
        return !(rejectHTML && type == .html) && item.setData(data, forType: type)
    })

    let result = await write(incoming, to: clipboard, operation: ClipboardOperation())
    let observed = await withCheckedContinuation { completion in
        clipboard.observeChange(operation: ClipboardOperation()) {
            completion.resume(returning: $0)
        }
    }

    if rejectHTML {
        guard case .failed = result else { Issue.record("Expected a rejected write"); return }
        #expect(board.preparationViews == [original, original])
        #expect(board.publicationViews.isEmpty)
        #expect(board.visibleContents == original)
        #expect(observed?.count == 1)
        #expect(observed?.isRemoteWrite == false)
    } else {
        guard case let .written(count) = result else { Issue.record("Expected a completed write"); return }
        #expect(board.preparationViews == [original, original, original])
        #expect(board.publicationViews == [[], incoming])
        #expect(board.visibleContents == incoming)
        #expect(observed?.count == count)
        #expect(observed?.isRemoteWrite == true)
    }
}

@Test @MainActor func systemClipboardReadsAndWritesOnlyFileURLsForAFinderCopy() async throws {
    let files: ClipboardContents = [
        [.init(.fileURL, Data("file:///tmp/first%20file.txt".utf8))],
        [.init(.fileURL, Data("file:///tmp/folder/".utf8))],
    ] + (0..<256).map { [.init(.fileURL, Data("file:///tmp/sample-\($0).txt".utf8))] }
    let source = RecordingPasteboard(contents: [
        files[0] + [.init(.plainText, Data("first file.txt".utf8))],
        [.init(.plainText, Data("unrelated representation".utf8))],
    ] + files.dropFirst())
    let clipboard = SystemClipboard(makePasteboard: { source })
    let snapshot = await withCheckedContinuation { completion in
        clipboard.readContents(at: 1, maximumBytes: 4096, operation: ClipboardOperation()) {
            completion.resume(returning: $0)
        }
    }
    guard case let .contents(read) = snapshot else {
        Issue.record("Expected Finder's file URL items")
        return
    }
    #expect(read == files)

    let destination = RecordingPasteboard(contents: [])
    let result = await write(read, to: SystemClipboard(makePasteboard: { destination }), operation: ClipboardOperation())
    guard case .written = result else { Issue.record("Expected file URLs to be published"); return }
    #expect(destination.visibleContents == files)
}

@Test @MainActor func systemClipboardReadsOnlyPNGWhenTheSameItemOffersOversizedTIFF() async {
    let source = PromisedImagePasteboard(types: [[.tiff, .png]], tiffBytes: ClipboardPayload.maximumBytes + 1)
    let snapshot = await readImages(from: source)

    #expect(source.requests == [.png])
    guard case let .contents(items) = snapshot else {
        Issue.record("Expected PNG contents, got \(snapshot)")
        return
    }
    #expect(items == [[.init(.png, source.png)]])
}

@Test(arguments: [false, true])
@MainActor func systemClipboardReadsTIFFWhenItsItemHasNoPNG(pngInAnotherItem: Bool) async {
    let types: [[NSPasteboard.PasteboardType]] = pngInAnotherItem ? [[.png], [.tiff]] : [[.tiff]]
    let source = PromisedImagePasteboard(types: types, tiffBytes: 4)
    let snapshot = await readImages(from: source)

    #expect(source.requests == (pngInAnotherItem ? [.png, .tiff] : [.tiff]))
    guard case let .contents(items) = snapshot else {
        Issue.record("Expected TIFF contents, got \(snapshot)")
        return
    }
    let tiff = ClipboardRepresentation(.tiff, Data([0x49, 0x49, 0x49, 0x49]))
    let expected: ClipboardContents = pngInAnotherItem ? [[.init(.png, source.png)], [tiff]] : [[tiff]]
    #expect(items == expected)
}

@MainActor private func readImages(from source: PromisedImagePasteboard) async -> ClipboardSnapshot {
    let clipboard = SystemClipboard(makePasteboard: { source })
    return await withCheckedContinuation { completion in
        clipboard.readContents(at: 1, maximumBytes: ClipboardPayload.maximumBytes, operation: ClipboardOperation()) {
            completion.resume(returning: $0)
        }
    }
}

private enum WriteInterruption: CaseIterable {
    case localCopy, cancellation
}

@Test(arguments: WriteInterruption.allCases)
@MainActor private func systemClipboardDoesNotPublishAnInterruptedWrite(_ interruption: WriteInterruption) async {
    let original: ClipboardContents = [[ClipboardRepresentation(.plainText, Data("原有内容".utf8))]]
    let local: ClipboardContents = [[ClipboardRepresentation(.plainText, Data("本机新复制".utf8))]]
    let incoming: ClipboardContents = [[
        ClipboardRepresentation(.plainText, Data("远端复制".utf8)),
        ClipboardRepresentation(.html, Data("<b>远端复制</b>".utf8)),
    ]]
    let board = RecordingPasteboard(contents: original)
    let operation = ClipboardOperation()
    let clipboard = SystemClipboard(makePasteboard: { board }, setData: { item, data, type in
        if type == .html {
            switch interruption {
            case .localCopy: board.replaceFromOtherApp(local)
            case .cancellation: operation.cancel()
            }
        }
        return item.setData(data, forType: type)
    })

    let result = await write(incoming, to: clipboard, operation: operation)

    guard case .changed = result else {
        Issue.record("Expected an interrupted write")
        return
    }
    #expect(board.publicationViews.isEmpty)
    #expect(board.visibleContents == (interruption == .localCopy ? local : original))
}

@MainActor private func write(
    _ contents: ClipboardContents, to clipboard: SystemClipboard, operation: ClipboardOperation
) async -> ClipboardWriteResult {
    await withCheckedContinuation { completion in
        clipboard.writeContents(contents, at: 1, operation: operation) {
            completion.resume(returning: $0)
        }
    }
}

@Test(.timeLimit(.minutes(1)))
@MainActor func systemClipboardCanInvalidateAnAdmittedWriteBeforePublication() async {
    let original: ClipboardContents = [[.init(.plainText, Data("原有内容".utf8))]]
    let incoming: ClipboardContents = [[.init(.fileURL, Data("file:///tmp/received.txt".utf8))]]
    let board = RecordingPasteboard(contents: original)
    let operation = ClipboardOperation()
    let admitted = AsyncStream.makeStream(of: Void.self)
    defer { admitted.continuation.finish() }
    let release = DispatchSemaphore(value: 0)
    let clipboard = SystemClipboard(observeChange: { ClipboardChange(count: board.changeCount) },
                                    loadItems: { .items([]) }) { contents in
        { _, claimCommit in
            admitted.continuation.yield()
            guard release.wait(timeout: .now() + .seconds(5)) == .success else { return .failed }
            guard claimCommit() else { return .changed }
            board.replaceFromOtherApp(contents)
            return .written(changeCount: board.changeCount)
        }
    }

    let writeTask = Task { await write(incoming, to: clipboard, operation: operation) }
    var admissions = admitted.stream.makeAsyncIterator()
    await admissions.next()
    #expect(!operation.cancel())
    #expect(operation.cancel(respectingAdmission: false))
    release.signal()
    let result = await writeTask.value

    guard case .changed = result else {
        Issue.record("Expected an invalidated write")
        return
    }
    #expect(board.visibleContents == original)
    #expect(board.changeCount == 1)
}

private final class PromisedImagePasteboard: NSObject, SystemPasteboardAccess, NSPasteboardItemDataProvider, Sendable {
    private let types: [[NSPasteboard.PasteboardType]]
    private let tiffBytes: Int
    private let requestedTypes = Mutex<[NSPasteboard.PasteboardType]>([])
    let png = Data([0x89, 0x50, 0x4E, 0x47])

    init(types: [[NSPasteboard.PasteboardType]], tiffBytes: Int) {
        self.types = types
        self.tiffBytes = tiffBytes
    }

    var requests: [NSPasteboard.PasteboardType] { requestedTypes.withLock { $0 } }
    var changeCount: Int { 1 }
    var pasteboardItems: [NSPasteboardItem]? {
        types.map { itemTypes in
            let item = NSPasteboardItem()
            #expect(item.setDataProvider(self, forTypes: itemTypes))
            return item
        }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        requestedTypes.withLock { $0.append(type) }
        let data = type == .tiff ? Data(repeating: 0x49, count: tiffBytes) : png
        #expect(item.setData(data, forType: type))
    }

    func clearContents() -> Int { changeCount }
    func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool { false }
}

private final class RecordingPasteboard: SystemPasteboardAccess, Sendable {
    private struct State {
        var count = 1
        var contents: ClipboardContents
        var preparationViews: [ClipboardContents] = []
        var publicationViews: [ClipboardContents] = []
    }

    private let state: Mutex<State>

    init(contents: ClipboardContents) {
        state = Mutex(State(contents: contents))
    }

    var changeCount: Int { state.withLock { $0.count } }
    var pasteboardItems: [NSPasteboardItem]? {
        visibleContents.map { representations in
            let item = NSPasteboardItem()
            for representation in representations {
                if let type = Self.formats.first(where: { $0.value == representation.format })?.key {
                    item.setData(representation.data, forType: type)
                }
            }
            return item
        }
    }
    var visibleContents: ClipboardContents { state.withLock { $0.contents } }
    var preparationViews: [ClipboardContents] { state.withLock { $0.preparationViews } }
    var publicationViews: [ClipboardContents] { state.withLock { $0.publicationViews } }

    func recordPreparation() {
        state.withLock { $0.preparationViews.append($0.contents) }
    }

    func replaceFromOtherApp(_ contents: ClipboardContents) {
        state.withLock {
            $0.count += 1
            $0.contents = contents
        }
    }

    func clearContents() -> Int {
        state.withLock {
            $0.count += 1
            $0.contents = []
            $0.publicationViews.append($0.contents)
            return $0.count
        }
    }

    private static let formats: [NSPasteboard.PasteboardType: ClipboardFormat] = [
        .string: .plainText, .html: .html, .png: .png, .fileURL: .fileURL,
    ]

    func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool {
        guard let items = objects as? [NSPasteboardItem] else { return false }
        let contents: ClipboardContents = items.map { item in
            item.types.compactMap { type in
                guard let format = Self.formats[type], let data = item.data(forType: type) else { return nil }
                return ClipboardRepresentation(format, data)
            }
        }
        state.withLock {
            $0.contents += contents
            $0.publicationViews.append($0.contents)
        }
        return true
    }
}
