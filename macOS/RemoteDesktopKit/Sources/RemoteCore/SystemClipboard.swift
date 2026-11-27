import AppKit
import os

@MainActor public final class SystemClipboard: Clipboard {
    private struct RemoteWrite: Equatable, Sendable {
        var isInProgress = false
        var changeCount: Int?
    }

    private let pasteboard: NSPasteboard
    private let remoteWrite: OSAllocatedUnfairLock<RemoteWrite>
    private let reader: ClipboardReader
    private let writer: ClipboardWriter

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        let name = pasteboard.name
        let remoteWrite = OSAllocatedUnfairLock(initialState: RemoteWrite())
        self.remoteWrite = remoteWrite
        writer = ClipboardWriter { contents, changeCount, operation in
            Self.write(contents, to: NSPasteboard(name: name), at: changeCount, operation: operation,
                       remoteWrite: remoteWrite)
        }
        reader = ClipboardReader(matchesChangeCount: { count in
            NSPasteboard(name: name).changeCount == count &&
                remoteWrite.withLock { !$0.isInProgress && $0.changeCount != count }
        }) {
            guard let items = NSPasteboard(name: name).pasteboardItems else { return .unavailable }
            guard items.count <= ClipboardPayload.maximumItems else { return .tooManyItems }
            let declared = items.map { (item: $0, types: $0.types) }
            guard declared.allSatisfy({ $0.types.count <= ClipboardPayload.maximumFormatsPerItem }) else {
                return .tooManyItems
            }
            guard !declared.contains(where: { $0.types.contains(.fileURL) }) else { return .items([]) }
            return .items(declared.map { item, types in
                types.compactMap { type in
                    guard let format = ClipboardFormat.allCases.first(where: { $0.pasteboardType == type }) else { return nil }
                    return (format, {
                        format == .plainText ? item.string(forType: type).map { Data($0.utf8) } : item.data(forType: type)
                    })
                }
            })
        }
    }

    public var changeCount: Int { pasteboard.changeCount }

    public var observedChange: ClipboardChange? {
        let before = remoteWrite.withLock { $0 }
        guard !before.isInProgress else { return nil }
        let count = changeCount
        guard remoteWrite.withLock({ $0 == before }) else { return nil }
        return ClipboardChange(count: count, isRemoteWrite: count == before.changeCount)
    }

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
        remoteWrite: OSAllocatedUnfairLock<RemoteWrite>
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
        guard pasteboard.changeCount == changeCount else { return .changed }
        let admitted = remoteWrite.withLock { state in
            guard operation.beginWrite() else { return false }
            state.isInProgress = true
            return true
        }
        guard admitted else { return .changed }
        let count = pasteboard.clearContents()
        let written = pasteboard.writeObjects(items)
        remoteWrite.withLock { $0 = RemoteWrite(changeCount: count) }
        return written ? .written(changeCount: count) : .failed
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
    package enum LoadedItems {
        case items([[Representation]])
        case tooManyItems
        case unavailable
    }

    private let matchesChangeCount: @Sendable (Int) -> Bool
    private let loadItems: @Sendable () -> LoadedItems
    private let queue = DispatchQueue(label: "mac-desktop.clipboard-reader", qos: .utility)

    package init(matchesChangeCount: @escaping @Sendable (Int) -> Bool = { _ in true },
                 loadItems: @escaping @Sendable () -> LoadedItems) {
        self.matchesChangeCount = matchesChangeCount
        self.loadItems = loadItems
    }

    @MainActor package func readContents(
        at expectedCount: Int, maximumBytes: Int, operation: ClipboardOperation,
        completion: @escaping @MainActor (ClipboardSnapshot) -> Void
    ) {
        queue.async {
            guard !operation.isCancelled else { return }
            let snapshot: ClipboardSnapshot = autoreleasepool {
                guard matchesChangeCount(expectedCount) else { return .readFailed }
                let result = self.snapshot(maximumBytes: maximumBytes, operation: operation)
                return matchesChangeCount(expectedCount) ? result : .readFailed
            }
            guard !operation.isCancelled else { return }
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    private func snapshot(maximumBytes: Int, operation: ClipboardOperation) -> ClipboardSnapshot {
        guard !operation.isCancelled else { return .readFailed }
        let items: [[Representation]]
        switch loadItems() {
        case let .items(loaded): items = loaded
        case .tooManyItems: return .tooManyItems
        case .unavailable: return .readFailed
        }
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
