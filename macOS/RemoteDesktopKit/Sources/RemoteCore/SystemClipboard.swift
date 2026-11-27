import AppKit
import os

@MainActor public final class SystemClipboard: Clipboard {
    private let pasteboard: NSPasteboard
    private let reader: ClipboardReader
    private let writer: ClipboardWriter

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        let name = pasteboard.name
        let lastRemoteWrite = OSAllocatedUnfairLock(initialState: Optional<Int>.none)
        writer = ClipboardWriter { contents, changeCount, operation in
            Self.write(contents, to: NSPasteboard(name: name), at: changeCount, operation: operation) { count in
                lastRemoteWrite.withLock { $0 = count }
            }
        }
        reader = ClipboardReader(matchesChangeCount: { count in
            NSPasteboard(name: name).changeCount == count && lastRemoteWrite.withLock { $0 != count }
        }) {
            guard let items = NSPasteboard(name: name).pasteboardItems else { return nil }
            let declared = items.map { (item: $0, types: $0.types) }
            guard !declared.contains(where: { $0.types.contains(.fileURL) }) else { return [] }
            return declared.map { item, types in
                types.compactMap { type in
                    guard let format = ClipboardFormat.allCases.first(where: { $0.pasteboardType == type }) else { return nil }
                    return (format, {
                        format == .plainText ? item.string(forType: type).map { Data($0.utf8) } : item.data(forType: type)
                    })
                }
            }
        }
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func readContents(
        at changeCount: Int, maximumBytes: Int, operation: ClipboardOperation,
        completion: @escaping @MainActor (ClipboardSnapshot) -> Void
    ) {
        reader.readContents(at: changeCount, maximumBytes: maximumBytes, operation: operation, completion: completion)
    }

    public func writeContents(
        _ contents: ClipboardContents, at changeCount: Int, operation: ClipboardOperation,
        completion: @escaping @MainActor (ClipboardWriteResult) -> Void
    ) {
        writer.writeContents(contents, at: changeCount, operation: operation, completion: completion)
    }

    private nonisolated static func write(
        _ contents: ClipboardContents, to pasteboard: NSPasteboard, at changeCount: Int, operation: ClipboardOperation,
        recordWrite: (Int) -> Void
    ) -> ClipboardWriteResult {
        guard !contents.isEmpty else { return .failed }
        var items: [NSPasteboardItem] = []
        for representations in contents {
            guard !operation.isCancelled else { return .changed }
            let item = NSPasteboardItem()
            for representation in representations {
                let type = representation.format.pasteboardType
                if representation.format == .plainText {
                    guard let text = String(data: representation.data, encoding: .utf8),
                          item.setString(text, forType: type) else { return .failed }
                } else {
                    guard item.setData(representation.data, forType: type) else { return .failed }
                }
            }
            items.append(item)
        }
        guard pasteboard.changeCount == changeCount, operation.beginWrite() else { return .changed }
        let count = pasteboard.clearContents()
        recordWrite(count)
        return pasteboard.writeObjects(items) ? .written(changeCount: count) : .failed
    }
}

package struct ClipboardWriter: Sendable {
    private let write: @Sendable (ClipboardContents, Int, ClipboardOperation) -> ClipboardWriteResult
    private let queue = DispatchQueue(label: "mac-desktop.clipboard-writer", qos: .utility)

    package init(write: @escaping @Sendable (ClipboardContents, Int, ClipboardOperation) -> ClipboardWriteResult) {
        self.write = write
    }

    @MainActor package func writeContents(
        _ contents: ClipboardContents, at changeCount: Int, operation: ClipboardOperation,
        completion: @escaping @MainActor (ClipboardWriteResult) -> Void
    ) {
        queue.async {
            guard !operation.isCancelled else { return }
            let result = autoreleasepool { write(contents, changeCount, operation) }
            DispatchQueue.main.async { completion(result) }
        }
    }
}

package struct ClipboardReader: Sendable {
    package typealias Representation = (format: ClipboardFormat, read: () -> Data?)
    private let matchesChangeCount: @Sendable (Int) -> Bool
    private let loadItems: @Sendable () -> [[Representation]]?

    package init(matchesChangeCount: @escaping @Sendable (Int) -> Bool = { _ in true },
                 loadItems: @escaping @Sendable () -> [[Representation]]?) {
        self.matchesChangeCount = matchesChangeCount
        self.loadItems = loadItems
    }

    @MainActor package func readContents(
        at expectedCount: Int, maximumBytes: Int, operation: ClipboardOperation,
        completion: @escaping @MainActor (ClipboardSnapshot) -> Void
    ) {
        // A superseded read may still be waiting on its provider.
        DispatchQueue.global(qos: .utility).async {
            guard !operation.isCancelled else { return }
            let snapshot: ClipboardSnapshot = autoreleasepool {
                guard matchesChangeCount(expectedCount) else { return .readFailed }
                let result = self.snapshot(maximumBytes: maximumBytes, operation: operation)
                return matchesChangeCount(expectedCount) ? result : .readFailed
            }
            if operation.isCancelled {
                guard case .tooLarge = snapshot else { return }
            }
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    private func snapshot(maximumBytes: Int, operation: ClipboardOperation) -> ClipboardSnapshot {
        guard !operation.isCancelled, let items = loadItems() else { return .readFailed }
        var contents: ClipboardContents = []
        var remaining = maximumBytes
        for item in items {
            var representations: [ClipboardRepresentation] = []
            for entry in item {
                guard !operation.isCancelled, let data = entry.read() else { return .readFailed }
                // Stop requesting representations once the total exceeds the limit.
                guard data.count <= remaining else { return .tooLarge }
                remaining -= data.count
                representations.append(ClipboardRepresentation(entry.format, data))
            }
            if !representations.isEmpty { contents.append(representations) }
        }
        return .contents(contents)
    }
}

private extension ClipboardFormat {
    var pasteboardType: NSPasteboard.PasteboardType {
        switch self {
        case .plainText: .string
        case .rtf: .rtf
        case .html: .html
        case .png: .png
        case .tiff: .tiff
        }
    }
}
