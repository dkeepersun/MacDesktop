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
    var pasteboardItems: [NSPasteboardItem]? { nil }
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

    func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool {
        guard let items = objects as? [NSPasteboardItem] else { return false }
        let representations: [NSPasteboard.PasteboardType: ClipboardFormat] = [
            .string: .plainText, .html: .html, .png: .png,
        ]
        let contents: ClipboardContents = items.map { item in
            item.types.compactMap { type in
                guard let format = representations[type], let data = item.data(forType: type) else { return nil }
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
