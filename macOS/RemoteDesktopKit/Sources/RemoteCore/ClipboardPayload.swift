import Foundation

struct ClipboardPayload {
    private struct Representation: Codable {
        let format: ClipboardFormat
        let byteCount: Int
    }

    static let maximumBytes = 20 * 1024 * 1024
    private static let maximumManifestBytes = 20 * 1024 * 1024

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
        let manifest = items.map { item in
            item.map { Representation(format: $0.format, byteCount: $0.data.count) }
        }
        guard var payload = try? JSONEncoder().encode(manifest),
              payload.count <= Self.maximumManifestBytes else { return nil }
        manifestByteCount = payload.count
        payload.reserveCapacity(payload.count + byteCount)
        for representation in items.joined() { payload.append(representation.data) }
        bytes = payload
    }

    static func manifestLength(of message: TransferControl) -> Int? {
        if let count = message.manifestByteCount {
            guard message.contentType == nil, (1...maximumManifestBytes).contains(count) else { return nil }
            return count
        }
        return message.contentType == ClipboardFormat.plainText.rawValue ? 0 : nil
    }

    static func decode(_ bytes: Data, manifestByteCount: Int) -> ClipboardContents? {
        if manifestByteCount == 0 {
            guard String(data: bytes, encoding: .utf8) != nil else { return nil }
            return [[ClipboardRepresentation(.plainText, bytes)]]
        }
        guard let manifest = try? JSONDecoder().decode([[Representation]].self, from: bytes.prefix(manifestByteCount)),
              !manifest.isEmpty else { return nil }

        var offset = manifestByteCount
        var contents: ClipboardContents = []
        for entries in manifest {
            guard !entries.isEmpty, entries.count <= ClipboardFormat.allCases.count else { return nil }
            var formats: Set<ClipboardFormat> = []
            var item: [ClipboardRepresentation] = []
            for entry in entries {
                guard formats.insert(entry.format).inserted,
                      (0...(bytes.count - offset)).contains(entry.byteCount) else { return nil }
                let end = offset + entry.byteCount
                let data = bytes.subdata(in: offset..<end)
                if entry.format == .plainText, String(data: data, encoding: .utf8) == nil { return nil }
                item.append(ClipboardRepresentation(entry.format, data))
                offset = end
            }
            contents.append(item)
        }
        return offset == bytes.count ? contents : nil
    }
}
