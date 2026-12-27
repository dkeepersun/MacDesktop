import Foundation

struct ClipboardPayload: Sendable {
    private struct Representation: Codable, Sendable {
        let format: ClipboardFormat
        let byteCount: Int
    }

    enum Preparation: Sendable {
        case ready(ClipboardPayload)
        case files([URL])
        case invalidContent
        case tooLarge
        case tooManyItems
        case unavailable
    }

    static let maximumBytes = 20 * 1024 * 1024
    static let maximumItems = 256
    static let maximumFormatsPerItem = 32
    private static let maximumManifestBytes = 512 * 1024

    let bytes: Data
    let byteCount: Int
    let manifestByteCount: Int?

    static func needsPreparationOffMain(_ snapshot: ClipboardSnapshot) -> Bool {
        guard case let .contents(items) = snapshot else { return false }
        if exceedsItemLimits(items) { return items.joined().contains { $0.format == .fileURL } }
        guard singlePlainText(in: items) == nil, let size = contentSize(items) else { return false }
        return size > 1024 * 1024
    }

    static func prepare(_ snapshot: ClipboardSnapshot) -> Preparation {
        switch snapshot {
        case .tooLarge: return .tooLarge
        case .tooManyItems: return .tooManyItems
        case .readFailed: return .invalidContent
        case let .contents(items):
            let files = items.joined().filter { $0.format == .fileURL }
            if !files.isEmpty {
                var urls: [URL] = []
                for file in files {
                    guard let uri = String(data: file.data, encoding: .utf8),
                          let url = URL(string: uri), url.isFileURL,
                          url.host() == nil || url.host() == "" || url.host() == "localhost",
                          url.path.hasPrefix("/"), url.path != "/" else { return .invalidContent }
                    urls.append(url)
                }
                return .files(urls)
            }
            guard !exceedsItemLimits(items) else { return .tooManyItems }
            guard items.joined().contains(where: { $0.format != .concealed }),
                  items.allSatisfy({ !$0.isEmpty }) else { return .unavailable }
            guard let size = contentSize(items) else { return .tooLarge }
            guard let payload = ClipboardPayload(items: items, byteCount: size) else { return .unavailable }
            return .ready(payload)
        }
    }

    private static func exceedsItemLimits(_ items: ClipboardContents) -> Bool {
        items.count > maximumItems || items.contains { $0.count > maximumFormatsPerItem }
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

        let manifest = items.map { item in
            item.map { Representation(format: $0.format, byteCount: $0.data.count) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard var payload = try? encoder.encode(manifest), payload.count <= Self.maximumManifestBytes else { return nil }

        manifestByteCount = payload.count
        payload.reserveCapacity(payload.count + byteCount)
        for representation in items.joined() {
            guard !Task.isCancelled else { return nil }
            payload.append(representation.data)
        }
        bytes = payload
    }

    static func manifestLength(of message: TransferControl) -> Int? {
        if let count = message.manifestByteCount {
            guard message.contentType == nil, (1...maximumManifestBytes).contains(count) else { return nil }
            return count
        }
        return message.contentType == ClipboardFormat.plainText.rawValue ? 0 : nil
    }

    static func decodePlainText(_ bytes: Data) -> ClipboardContents? {
        guard String(data: bytes, encoding: .utf8) != nil else { return nil }
        return [[ClipboardRepresentation(.plainText, bytes)]]
    }

    struct Manifest {
        private let items: [[Representation]]

        init?(_ data: Data, byteCount: Int) {
            // JSONDecoder also accepts UTF-16/32. A transfer manifest must be UTF-8 JSON.
            guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
                  let items = try? JSONDecoder().decode([[Representation]].self, from: data),
                  (1...maximumItems).contains(items.count) else { return nil }

            var remaining = byteCount
            for item in items {
                guard (1...maximumFormatsPerItem).contains(item.count),
                      Set(item.map(\.format)).count == item.count else { return nil }
                for entry in item {
                    guard entry.format != .fileURL, (0...remaining).contains(entry.byteCount) else { return nil }
                    remaining -= entry.byteCount
                }
            }
            guard remaining == 0 else { return nil }
            self.items = items
        }

        func contents(from bytes: Data) -> ClipboardContents? {
            var offset = bytes.startIndex
            var contents: ClipboardContents = []
            for item in items {
                var representations: [ClipboardRepresentation] = []
                for entry in item {
                    let end = offset + entry.byteCount
                    let data = bytes[offset..<end]
                    if entry.format == .plainText, String(data: data, encoding: .utf8) == nil { return nil }
                    representations.append(ClipboardRepresentation(entry.format, data))
                    offset = end
                }
                contents.append(representations)
            }
            return contents
        }
    }
}
