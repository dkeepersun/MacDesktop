import ApplicationServices
import Foundation
import UniformTypeIdentifiers

@MainActor public final class SystemClipboard: Clipboard {
    package enum WriteSource: Sendable { case local, remote }

    public static let general = SystemClipboard()

    private let queue: DispatchQueue
    private let readChange: @Sendable () -> ClipboardChange?
    private let replaceContents: @Sendable (ClipboardContents, WriteSource) -> ClipboardWriteResult
    private let reader: ClipboardReader
    private let writer: ClipboardWriter

    private convenience init() {
        let queue = DispatchQueue(label: "mac-desktop.clipboard", qos: .utility)
        let pasteboard = NativePasteboard(queue: queue)
        self.init(queue: queue, observeChange: pasteboard.observeChange, loadItems: pasteboard.loadItems,
                  replaceContents: pasteboard.replaceContents)
    }

    package init(
        queue: DispatchQueue = DispatchQueue(label: "mac-desktop.clipboard", qos: .utility),
        observeChange: @escaping @Sendable () -> ClipboardChange?,
        loadItems: @escaping @Sendable () -> ClipboardReader.LoadedItems,
        replaceContents: @escaping @Sendable (ClipboardContents, WriteSource) -> ClipboardWriteResult
    ) {
        self.queue = queue
        readChange = observeChange
        self.replaceContents = replaceContents
        reader = ClipboardReader(queue: queue, matchesChangeCount: { expected in
            guard let observed = observeChange() else { return false }
            return observed.count == expected && !observed.isRemoteWrite
        }, loadItems: loadItems)
        writer = ClipboardWriter(queue: queue) { contents, expected, operation in
            guard let observed = observeChange() else { return .failed }
            guard observed.count == expected, operation.beginWrite() else { return .changed }
            return replaceContents(contents, .remote)
        }
    }

    public func copyText(_ text: String) async -> Bool {
        let contents = [[ClipboardRepresentation(.plainText, Data(text.utf8))]]
        return await withCheckedContinuation { completion in
            queue.async { [replaceContents] in
                let result = autoreleasepool { replaceContents(contents, .local) }
                if case .written = result {
                    completion.resume(returning: true)
                } else {
                    completion.resume(returning: false)
                }
            }
        }
    }

    public func observeChange(
        operation: ClipboardOperation, completion: @escaping @MainActor (ClipboardChange?) -> Void
    ) {
        queue.async { [readChange] in
            guard !operation.isCancelled else { return }
            let change = autoreleasepool { readChange() }
            DispatchQueue.main.async { completion(change) }
        }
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
}

// The private Pasteboard Manager connection and generation are confined to the serial queue.
private final class NativePasteboard: @unchecked Sendable {
    private let queue: DispatchQueue
    private var reference: Pasteboard?
    private var generation = 0
    private var isRemoteWrite = false

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func observeChange() -> ClipboardChange? {
        guard let pasteboard = connect() else { return nil }
        if PasteboardSynchronize(pasteboard).contains(.modified) {
            generation += 1
            isRemoteWrite = false
        }
        return ClipboardChange(count: generation, isRemoteWrite: isRemoteWrite)
    }

    func loadItems() -> ClipboardReader.LoadedItems {
        guard let pasteboard = connect() else { return .unavailable }
        var count = 0
        guard PasteboardGetItemCount(pasteboard, &count) == noErr else { return .unavailable }
        guard count <= ClipboardPayload.maximumItems else { return .tooManyItems }

        var declarations: [(item: PasteboardItemID, types: [String])] = []
        for index in 0..<count {
            var itemID: PasteboardItemID?
            var flavors: CFArray?
            guard PasteboardGetItemIdentifier(pasteboard, index + 1, &itemID) == noErr, let itemID,
                  PasteboardCopyItemFlavors(pasteboard, itemID, &flavors) == noErr,
                  let types = flavors as? [String] else { return .unavailable }
            guard types.count <= ClipboardPayload.maximumFormatsPerItem else { return .tooManyItems }
            declarations.append((itemID, types))
        }
        guard !declarations.contains(where: { $0.types.contains(UTType.fileURL.identifier) }) else { return .items([]) }
        return .items(declarations.map { item, types in
            types.compactMap { type in
                guard let format = ClipboardFormat.allCases.first(where: { $0.pasteboardType.identifier == type }) else {
                    return nil
                }
                return (format, {
                    var data: CFData?
                    guard PasteboardCopyItemFlavorData(pasteboard, item, type as CFString, &data) == noErr else {
                        return nil
                    }
                    return data as Data?
                })
            }
        })
    }

    func replaceContents(_ contents: ClipboardContents, source: SystemClipboard.WriteSource) -> ClipboardWriteResult {
        guard !contents.isEmpty, let pasteboard = connect(), PasteboardClear(pasteboard) == noErr else { return .failed }
        let written = putItems(contents, into: pasteboard)
        let flags = PasteboardSynchronize(pasteboard)
        // Another local reference can still belong to this app after replacing our write.
        let ownsWrite = flags.contains(.clientIsOwner) && !flags.contains(.modified)
        isRemoteWrite = ownsWrite && source == .remote
        generation += 1
        guard ownsWrite else { return .changed }
        return written ? .written(changeCount: generation) : .failed
    }

    private func putItems(_ contents: ClipboardContents, into pasteboard: Pasteboard) -> Bool {
        for (index, representations) in contents.enumerated() {
            guard let item = PasteboardItemID(bitPattern: index + 1) else { return false }
            for representation in representations {
                let type = representation.format.pasteboardType.identifier as CFString
                guard PasteboardPutItemFlavor(pasteboard, item, type, representation.data as CFData, []) == noErr else {
                    return false
                }
            }
        }
        return true
    }

    private func connect() -> Pasteboard? {
        dispatchPrecondition(condition: .onQueue(queue))
        if reference == nil {
            var connection: Pasteboard?
            guard PasteboardCreate("com.apple.pasteboard.clipboard" as CFString, &connection) == noErr else { return nil }
            reference = connection
        }
        return reference
    }
}

package struct ClipboardWriter: Sendable {
    private let write: @Sendable (ClipboardContents, Int, ClipboardOperation) -> ClipboardWriteResult
    private let queue: DispatchQueue

    package init(queue: DispatchQueue = DispatchQueue(label: "mac-desktop.clipboard-writer", qos: .utility),
                 write: @escaping @Sendable (ClipboardContents, Int, ClipboardOperation) -> ClipboardWriteResult) {
        self.queue = queue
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
    private let queue: DispatchQueue
    private let matchesChangeCount: @Sendable (Int) -> Bool

    package init(queue: DispatchQueue = DispatchQueue(label: "mac-desktop.clipboard-reader", qos: .utility),
                 matchesChangeCount: @escaping @Sendable (Int) -> Bool = { _ in true },
                 loadItems: @escaping @Sendable () -> LoadedItems) {
        self.queue = queue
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
                guard !operation.isCancelled else { return .readFailed }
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
    var pasteboardType: UTType {
        switch self {
        case .plainText: .utf8PlainText
        case .rtf: .rtf
        case .html: .html
        case .png: .png
        case .tiff: .tiff
        }
    }
}
