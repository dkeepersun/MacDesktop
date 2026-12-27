import AppKit
import Foundation

@MainActor public final class SystemClipboard: Clipboard {
    package enum WriteSource: Sendable { case local, remote }
    package typealias PreparedWrite = (WriteSource, () -> Bool) -> ClipboardWriteResult

    public static let general = SystemClipboard()

    private let queue: DispatchQueue
    private let readChange: @Sendable () -> ClipboardChange?
    private let prepareContents: @Sendable (ClipboardContents) -> PreparedWrite?
    private let reader: ClipboardReader
    private let writer: ClipboardWriter

    package convenience init(
        makePasteboard: @escaping @Sendable () -> any SystemPasteboardAccess = { NSPasteboard.general },
        setData: @escaping @Sendable (NSPasteboardItem, Data, NSPasteboard.PasteboardType) -> Bool = {
            $0.setData($1, forType: $2)
        }
    ) {
        let queue = DispatchQueue(label: "mac-desktop.clipboard", qos: .utility)
        let pasteboard = NativePasteboard(queue: queue, makePasteboard: makePasteboard, setData: setData)
        self.init(queue: queue, observeChange: pasteboard.observeChange, loadItems: pasteboard.loadItems,
                  prepareContents: pasteboard.prepareContents)
    }

    package init(
        queue: DispatchQueue = DispatchQueue(label: "mac-desktop.clipboard", qos: .utility),
        observeChange: @escaping @Sendable () -> ClipboardChange?,
        loadItems: @escaping @Sendable () -> ClipboardReader.LoadedItems,
        prepareContents: @escaping @Sendable (ClipboardContents) -> PreparedWrite?
    ) {
        self.queue = queue
        readChange = observeChange
        self.prepareContents = prepareContents
        reader = ClipboardReader(queue: queue, matchesChangeCount: { expected in
            guard let observed = observeChange() else { return false }
            return observed.count == expected && !observed.isRemoteWrite
        }, loadItems: loadItems)
        writer = ClipboardWriter(queue: queue) { contents, expected, operation in
            guard let publish = prepareContents(contents), let observed = observeChange() else { return .failed }
            guard observed.count == expected, operation.beginWrite() else { return .changed }
            return publish(.remote, operation.claimWriteCommit)
        }
    }

    public func copyText(_ text: String) async -> Bool {
        let contents = [[ClipboardRepresentation(.plainText, Data(text.utf8))]]
        return await withCheckedContinuation { completion in
            queue.async { [prepareContents] in
                let result = autoreleasepool { prepareContents(contents)?(.local, { true }) }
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

package protocol SystemPasteboardAccess: AnyObject {
    var changeCount: Int { get }
    var pasteboardItems: [NSPasteboardItem]? { get }
    func clearContents() -> Int
    func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool
}

extension NSPasteboard: SystemPasteboardAccess {}

// The pasteboard connection and its remote-write marker are confined to the serial queue.
private final class NativePasteboard: @unchecked Sendable {
    private let queue: DispatchQueue
    private let makePasteboard: @Sendable () -> any SystemPasteboardAccess
    private let setData: @Sendable (NSPasteboardItem, Data, NSPasteboard.PasteboardType) -> Bool
    private lazy var pasteboard = makePasteboard()
    private var remoteChangeCount: Int?

    init(
        queue: DispatchQueue, makePasteboard: @escaping @Sendable () -> any SystemPasteboardAccess,
        setData: @escaping @Sendable (NSPasteboardItem, Data, NSPasteboard.PasteboardType) -> Bool
    ) {
        self.queue = queue
        self.makePasteboard = makePasteboard
        self.setData = setData
    }

    func observeChange() -> ClipboardChange? {
        dispatchPrecondition(condition: .onQueue(queue))
        let count = pasteboard.changeCount
        return ClipboardChange(count: count, isRemoteWrite: remoteChangeCount == count)
    }

    func loadItems() -> ClipboardReader.LoadedItems {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let items = pasteboard.pasteboardItems else { return .unavailable }
        let declarations = items.map { (item: $0, types: $0.types) }
        let files = declarations.filter { $0.types.contains(.fileURL) }
        if !files.isEmpty {
            return .items(files.map { item, _ in
                [(.fileURL, { item.data(forType: .fileURL) })]
            })
        }
        guard items.count <= ClipboardPayload.maximumItems,
              declarations.allSatisfy({ $0.types.count <= ClipboardPayload.maximumFormatsPerItem }) else {
            return .tooManyItems
        }
        return .items(declarations.map { item, types in
            types.compactMap { type in
                guard let format = ClipboardFormat.allCases.first(where: { $0.pasteboardType == type }) else {
                    return nil
                }
                // The declared type marks the item as confidential, even without data.
                if format == .concealed { return (format, { Data() }) }
                return (format, { item.data(forType: type) })
            }
        })
    }

    func prepareContents(_ contents: ClipboardContents) -> SystemClipboard.PreparedWrite? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !contents.isEmpty else { return nil }
        var items: [NSPasteboardItem] = []
        for representations in contents {
            let item = NSPasteboardItem()
            for representation in representations {
                guard setData(item, representation.data, representation.format.pasteboardType) else { return nil }
            }
            items.append(item)
        }
        return { [self] source, claimCommit in
            guard claimCommit() else { return .changed }
            // writeObjects appends, so take ownership before publishing the complete batch.
            let count = pasteboard.clearContents()
            let written = pasteboard.writeObjects(items)
            guard pasteboard.changeCount == count else { return .changed }
            guard written else { return .failed }
            remoteChangeCount = source == .remote ? count : nil
            return .written(changeCount: count)
        }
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
                let result = self.snapshot(at: expectedCount, maximumBytes: maximumBytes, operation: operation)
                guard !operation.isCancelled else { return .readFailed }
                return matchesChangeCount(expectedCount) ? result : .readFailed
            }
            guard !operation.isCancelled else { return }
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    private func snapshot(at expectedCount: Int, maximumBytes: Int, operation: ClipboardOperation) -> ClipboardSnapshot {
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
                // A provider may have been waiting while the user made another copy.
                guard !operation.isCancelled, matchesChangeCount(expectedCount),
                      let data = entry.read() else { return .readFailed }
                // Stop requesting representations once the total exceeds the limit.
                if entry.format != .fileURL {
                    guard data.count <= remaining else { return .tooLarge }
                    remaining -= data.count
                }
                if entry.format == .plainText, String(data: data, encoding: .utf8) == nil { return .readFailed }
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
        case .concealed: NSPasteboard.PasteboardType(rawValue)
        case .fileURL: .fileURL
        }
    }
}
