import Foundation

struct ClipboardPayload: Sendable {
    private struct Representation: Codable, Equatable, Sendable {
        let format: ClipboardFormat
        let byteCount: Int
    }

    enum Preparation: Sendable {
        case ready(ClipboardPayload)
        case tooLarge
        case unavailable
    }

    static let maximumBytes = 20 * 1024 * 1024
    static let inlineBytes = 1024 * 1024
    static let inlineItems = 256
    private static let maximumWireBytes = (Int(UInt32.max) + 1) * TransferChunk.maximumPayloadSize
    private static let maximumItemBytes = 1024

    let bytes: Data
    let byteCount: Int
    let manifestByteCount: Int?

    static func needsPreparationOffMain(_ snapshot: ClipboardSnapshot) -> Bool {
        guard case let .contents(items) = snapshot else { return false }
        if items.count > inlineItems { return true }
        guard singlePlainText(in: items) == nil, let bytes = contentSize(items) else { return false }
        return bytes > inlineBytes
    }

    static func prepare(_ snapshot: ClipboardSnapshot) -> Preparation {
        switch snapshot {
        case .tooLarge: return .tooLarge
        case .readFailed: return .unavailable
        case let .contents(items):
            guard !items.isEmpty else { return .unavailable }
            guard let size = contentSize(items) else { return .tooLarge }
            guard let payload = ClipboardPayload(items: items, byteCount: size) else { return .unavailable }
            return .ready(payload)
        }
    }

    private static func contentSize(_ items: ClipboardContents) -> Int? {
        var remaining = maximumBytes
        for representation in items.joined() {
            guard representation.data.count <= remaining else { return nil }
            remaining -= representation.data.count
        }
        return maximumBytes - remaining
    }

    private static func singlePlainText(in items: ClipboardContents) -> Data? {
        guard items.count == 1, let item = items.first, item.count == 1,
              let text = item.first, text.format == .plainText else { return nil }
        return text.data
    }

    private init?(items: ClipboardContents, byteCount: Int) {
        self.byteCount = byteCount
        if let text = Self.singlePlainText(in: items) {
            bytes = text
            manifestByteCount = nil
            return
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var payload = Data([0x5B]) // [
        var previousEntries: [Representation] = []
        var encodedItem = Data()
        for (itemIndex, item) in items.enumerated() {
            guard !item.isEmpty, !Task.isCancelled else { return nil }
            let entries = item.map {
                Representation(format: $0.format, byteCount: $0.data.count)
            }
            if entries != previousEntries {
                guard let encoded = try? encoder.encode(entries) else { return nil }
                previousEntries = entries
                encodedItem = encoded
            }
            if itemIndex != 0 { payload.append(0x2C) }
            payload.append(encodedItem)
        }
        payload.append(0x5D)
        guard payload.count <= Self.maximumWireBytes - byteCount else { return nil }

        manifestByteCount = payload.count
        payload.reserveCapacity(payload.count + byteCount)
        for representation in items.joined() { payload.append(representation.data) }
        bytes = payload
    }

    static func manifestLength(of message: TransferControl, byteCount: Int) -> Int? {
        if let count = message.manifestByteCount {
            guard message.contentType == nil, (1...(maximumWireBytes - byteCount)).contains(count) else { return nil }
            return count
        }
        return message.contentType == ClipboardFormat.plainText.rawValue ? 0 : nil
    }

    static func decodePlainText(_ bytes: Data) -> ClipboardContents? {
        guard String(data: bytes, encoding: .utf8) != nil else { return nil }
        return [[ClipboardRepresentation(.plainText, bytes)]]
    }

    // Keep only one item's JSON in memory, then retain its validated representation lengths.
    struct Manifest: Sendable {
        private enum Position { case opening, nextItem, item, separator, closed }
        private struct ItemRun {
            let entries: [Representation]
            var count = 1
        }

        private let decoder = JSONDecoder()
        private var position = Position.opening
        private var item = Data()
        private var previousItem = Data()
        private var inString = false
        private var escaped = false
        private var depth = 0
        private var runs: [ItemRun] = []
        private(set) var itemCount = 0
        private var remainingContentBytes: Int

        init(byteCount: Int) {
            remainingContentBytes = byteCount
        }

        var isComplete: Bool { position == .closed && remainingContentBytes == 0 }

        mutating func append(_ bytes: Data) -> Bool {
            for byte in bytes {
                switch (position, byte) {
                case (.opening, 0x5B): // [
                    position = .nextItem
                case (.nextItem, 0x5B):
                    item.append(byte)
                    depth = 1
                    position = .item
                case (.separator, 0x2C): // ,
                    position = .nextItem
                case (.separator, 0x5D): // ]
                    position = .closed
                case (.item, _):
                    guard appendItemByte(byte) else { return false }
                case (_, 0x09...0x0A), (_, 0x0D), (_, 0x20):
                    continue
                default:
                    return false
                }
            }
            return true
        }

        private mutating func appendItemByte(_ byte: UInt8) -> Bool {
            // Literal NUL is invalid JSON and could trigger JSONDecoder's UTF-16/32 detection.
            guard item.count < ClipboardPayload.maximumItemBytes, byte != 0 else { return false }
            item.append(byte)
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true } // backslash
                else if byte == 0x22 { inString = false } // "
            } else {
                switch byte {
                case 0x22: inString = true
                case 0x5B: depth += 1
                case 0x5D: depth -= 1
                default: break
                }
            }
            guard depth == 0 else { return true }

            let entries: [Representation]
            if item == previousItem, let last = runs.last {
                entries = last.entries
            } else {
                guard String(data: item, encoding: .utf8) != nil,
                      let decoded = try? decoder.decode([Representation].self, from: item),
                      !decoded.isEmpty, decoded.count <= ClipboardFormat.allCases.count,
                      Set(decoded.map(\.format)).count == decoded.count else { return false }
                entries = decoded
                previousItem = item
            }
            for entry in entries {
                guard (0...remainingContentBytes).contains(entry.byteCount) else { return false }
                remainingContentBytes -= entry.byteCount
            }
            if let last = runs.indices.last, runs[last].entries == entries {
                runs[last].count += 1
            } else {
                runs.append(ItemRun(entries: entries))
            }
            itemCount += 1
            item.removeAll(keepingCapacity: true)
            position = .separator
            return true
        }

        func contents(from bytes: Data) -> ClipboardContents? {
            guard isComplete else { return nil }
            var offset = bytes.startIndex
            var contents: ClipboardContents = []
            for run in runs {
                for _ in 0..<run.count {
                    guard !Task.isCancelled else { return nil }
                    var item: [ClipboardRepresentation] = []
                    for entry in run.entries {
                        let end = offset + entry.byteCount
                        let data = bytes[offset..<end]
                        if entry.format == .plainText, String(data: data, encoding: .utf8) == nil { return nil }
                        item.append(ClipboardRepresentation(entry.format, data))
                        offset = end
                    }
                    contents.append(item)
                }
            }
            return contents
        }
    }

    struct ManifestReader: Sendable {
        static let chunkWindow: UInt64 = 64
        let id = UUID()
        private let chunks: AsyncStream<Data>.Continuation
        let result: Task<Manifest?, Never>

        init(byteCount: Int, onProgress: @escaping @MainActor (UUID, UInt64) -> Void,
             onInvalid: @escaping @MainActor (UUID) -> Void) {
            let stream = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(Int(Self.chunkWindow)))
            chunks = stream.continuation
            let id = id
            result = Task.detached(priority: .userInitiated) {
                var manifest = Manifest(byteCount: byteCount)
                var processed: UInt64 = 0
                for await chunk in stream.stream {
                    guard !Task.isCancelled else { return nil }
                    guard manifest.append(chunk) else {
                        stream.continuation.finish()
                        await onInvalid(id)
                        return nil
                    }
                    processed += 1
                    if processed.isMultiple(of: Self.chunkWindow / 2) { await onProgress(id, processed) }
                }
                return manifest.isComplete ? manifest : nil
            }
        }

        func append(_ data: Data) -> Bool {
            if case .enqueued = chunks.yield(data) { return true }
            return false
        }

        func finish() { chunks.finish() }

        func cancel() {
            result.cancel()
            chunks.finish()
        }
    }
}
