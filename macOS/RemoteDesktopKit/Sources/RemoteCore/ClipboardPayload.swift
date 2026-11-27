import Foundation

struct ClipboardPayload {
    private struct Representation: Decodable {
        let format: ClipboardFormat
        let byteCount: Int
    }

    static let maximumBytes = 20 * 1024 * 1024
    private static let maximumWireBytes = (Int(UInt32.max) + 1) * TransferChunk.maximumPayloadSize

    let bytes: Data
    let byteCount: Int
    let manifestByteCount: Int?

    init?(items: ClipboardContents, byteCount: Int) {
        self.byteCount = byteCount
        if items.count == 1, let item = items.first, item.count == 1,
           let text = item.first, text.format == .plainText {
            bytes = text.data
            manifestByteCount = nil
            return
        }

        var payload = Data([0x5B]) // [
        for (itemIndex, item) in items.enumerated() {
            if itemIndex != 0 { payload.append(0x2C) }
            payload.append(0x5B)
            for (index, representation) in item.enumerated() {
                if index != 0 { payload.append(0x2C) }
                // Format names are fixed ASCII tokens and lengths are decimal integers.
                let entry = #"{"format":"\#(representation.format.rawValue)","byteCount":\#(representation.data.count)}"#
                payload.append(contentsOf: entry.utf8)
            }
            payload.append(0x5D)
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
    struct Manifest {
        private enum Position { case opening, nextItem, item, separator, closed }

        private static let maximumItemBytes = 1024
        private let decoder = JSONDecoder()
        private var position = Position.opening
        private var item = Data()
        private var inString = false
        private var escaped = false
        private var depth = 0
        private var items: [[Representation]] = []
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
            guard item.count < Self.maximumItemBytes, byte != 0 else { return false }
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

            guard String(data: item, encoding: .utf8) != nil,
                  let entries = try? decoder.decode([Representation].self, from: item),
                  !entries.isEmpty, entries.count <= ClipboardFormat.allCases.count else { return false }
            var formats: Set<ClipboardFormat> = []
            for entry in entries {
                guard formats.insert(entry.format).inserted,
                      (0...remainingContentBytes).contains(entry.byteCount) else { return false }
                remainingContentBytes -= entry.byteCount
            }
            items.append(entries)
            item.removeAll(keepingCapacity: true)
            position = .separator
            return true
        }

        func contents(from bytes: Data) -> ClipboardContents? {
            guard isComplete else { return nil }
            var offset = bytes.startIndex
            var contents: ClipboardContents = []
            contents.reserveCapacity(items.count)
            for entries in items {
                var item: [ClipboardRepresentation] = []
                for entry in entries {
                    let end = offset + entry.byteCount
                    let data = bytes.subdata(in: offset..<end)
                    if entry.format == .plainText, String(data: data, encoding: .utf8) == nil { return nil }
                    item.append(ClipboardRepresentation(entry.format, data))
                    offset = end
                }
                contents.append(item)
            }
            return contents
        }
    }
}
