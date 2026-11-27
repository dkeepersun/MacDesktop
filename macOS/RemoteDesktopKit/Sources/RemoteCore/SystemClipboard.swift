import AppKit
import ApplicationServices

@MainActor public final class SystemClipboard: Clipboard {
    private let readChangeCount: @MainActor () -> Int
    private let replaceItems: @MainActor ([NSPasteboardItem]) -> (count: Int, written: Bool)
    private let reader: ClipboardReader
    private var remoteWriteCount: Int?
    private lazy var writer = ClipboardWriter { [weak self] contents, expectedCount, operation in
        guard let items = Self.prepareItems(contents, operation: operation) else {
            return operation.isCancelled ? .changed : .failed
        }
        return DispatchQueue.main.sync {
            guard let self, self.changeCount == expectedCount, operation.beginWrite() else { return .changed }
            let (count, written) = self.replaceItems(items)
            self.remoteWriteCount = count
            return written ? .written(changeCount: count) : .failed
        }
    }

    public convenience init(pasteboard: NSPasteboard = .general) {
        // Pasteboard Manager uses legacy names for these system pasteboards.
        let name = switch pasteboard.name {
        case .general: "com.apple.pasteboard.clipboard"
        case .find: "com.apple.pasteboard.find"
        default: pasteboard.name.rawValue
        }
        self.init(changeCount: { pasteboard.changeCount }, loadItems: {
            Self.loadItems(named: name)
        }, replaceItems: { items in
            let count = pasteboard.clearContents()
            return (count, pasteboard.writeObjects(items))
        })
    }

    package init(
        changeCount: @escaping @MainActor () -> Int,
        loadItems: @escaping @Sendable () -> ClipboardReader.LoadedItems,
        replaceItems: @escaping @MainActor ([NSPasteboardItem]) -> (count: Int, written: Bool)
    ) {
        readChangeCount = changeCount
        self.replaceItems = replaceItems
        reader = ClipboardReader(loadItems: loadItems)
    }

    public var changeCount: Int { readChangeCount() }

    public var observedChange: ClipboardChange? {
        let count = changeCount
        return ClipboardChange(count: count, isRemoteWrite: count == remoteWriteCount)
    }

    public func readContents(
        at changeCount: Int, maximumBytes: Int, operation: ClipboardOperation,
        completion: @escaping @MainActor (ClipboardSnapshot) -> Void
    ) {
        reader.readContents(at: changeCount, maximumBytes: maximumBytes, operation: operation, matchesChangeCount: { [weak self] count in
            guard let self else { return false }
            return self.changeCount == count && self.remoteWriteCount != count
        }, completion: completion)
    }

    public func writeContents(
        _ contents: ClipboardContents, at changeCount: Int, operation: ClipboardOperation,
        completion: @escaping @MainActor (ClipboardWriteResult) -> Void
    ) {
        writer.writeContents(contents, at: changeCount, operation: operation, completion: completion)
    }

    private nonisolated static func loadItems(named name: String) -> ClipboardReader.LoadedItems {
        // The connection and its flavor cache belong to this background read.
        var reference: Pasteboard?
        guard PasteboardCreate(name as CFString, &reference) == noErr, let reference else { return .unavailable }
        PasteboardSynchronize(reference)
        var count = 0
        guard PasteboardGetItemCount(reference, &count) == noErr else { return .unavailable }
        guard count <= ClipboardPayload.maximumItems else { return .tooManyItems }

        var declarations: [(item: PasteboardItemID, types: [String])] = []
        for index in 0..<count {
            var itemID: PasteboardItemID?
            var flavors: CFArray?
            guard PasteboardGetItemIdentifier(reference, index + 1, &itemID) == noErr, let itemID,
                  PasteboardCopyItemFlavors(reference, itemID, &flavors) == noErr,
                  let types = flavors as? [String] else { return .unavailable }
            guard types.count <= ClipboardPayload.maximumFormatsPerItem else { return .tooManyItems }
            declarations.append((itemID, types))
        }
        guard !declarations.contains(where: { $0.types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) }) else {
            return .items([])
        }
        return .items(declarations.map { item, types in
            types.compactMap { type in
                guard let format = ClipboardFormat.allCases.first(where: { $0.pasteboardType.rawValue == type }) else { return nil }
                return (format, {
                    var data: CFData?
                    guard PasteboardCopyItemFlavorData(reference, item, type as CFString, &data) == noErr else { return nil }
                    return data as Data?
                })
            }
        })
    }

    private nonisolated static func prepareItems(
        _ contents: ClipboardContents, operation: ClipboardOperation
    ) -> sending [NSPasteboardItem]? {
        guard !contents.isEmpty else { return nil }
        var items: [NSPasteboardItem] = []
        for representations in contents {
            guard !operation.isCancelled else { return nil }
            let item = NSPasteboardItem()
            for representation in representations {
                let type = representation.format.pasteboardType
                if representation.format == .plainText {
                    guard let text = String(data: representation.data, encoding: .utf8),
                          item.setString(text, forType: type) else { return nil }
                } else {
                    guard item.setData(representation.data, forType: type) else { return nil }
                }
            }
            items.append(item)
        }
        return items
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

    private let loadItems: @Sendable () -> LoadedItems
    private let queue = DispatchQueue(label: "mac-desktop.clipboard-reader", qos: .utility)

    package init(loadItems: @escaping @Sendable () -> LoadedItems) {
        self.loadItems = loadItems
    }

    @MainActor package func readContents(
        at expectedCount: Int, maximumBytes: Int, operation: ClipboardOperation,
        matchesChangeCount: @escaping @MainActor (Int) -> Bool = { _ in true },
        completion: @escaping @MainActor (ClipboardSnapshot) -> Void
    ) {
        queue.async {
            guard !operation.isCancelled else { return }
            let snapshot: ClipboardSnapshot = autoreleasepool {
                guard DispatchQueue.main.sync(execute: { matchesChangeCount(expectedCount) }) else { return .readFailed }
                let result = self.snapshot(maximumBytes: maximumBytes, operation: operation)
                guard !operation.isCancelled else { return .readFailed }
                return DispatchQueue.main.sync { matchesChangeCount(expectedCount) ? result : .readFailed }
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
                if entry.format == .plainText, String(data: data, encoding: .utf8) == nil { return .readFailed }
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
