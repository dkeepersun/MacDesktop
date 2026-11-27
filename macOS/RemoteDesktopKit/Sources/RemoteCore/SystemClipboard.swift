import AppKit

@MainActor public final class SystemClipboard: Clipboard {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func readContents(maximumBytes: Int) -> ClipboardSnapshot {
        guard let items = pasteboard.pasteboardItems,
              !items.contains(where: { $0.types.contains(.fileURL) }) else { return .contents([]) }

        var contents: ClipboardContents = []
        var remaining = maximumBytes
        for item in items {
            var representations: [ClipboardRepresentation] = []
            for type in item.types {
                guard let format = ClipboardFormat.allCases.first(where: { $0.pasteboardType == type }) else { continue }
                let data = format == .plainText ? item.string(forType: type).map { Data($0.utf8) } : item.data(forType: type)
                guard let data else { continue }
                // Request no further promised representations after reaching the limit.
                guard data.count <= remaining else { return .tooLarge }
                remaining -= data.count
                representations.append(ClipboardRepresentation(format, data))
            }
            if !representations.isEmpty { contents.append(representations) }
        }
        return .contents(contents)
    }

    public func writeContents(_ contents: ClipboardContents) -> Int? {
        guard !contents.isEmpty else { return nil }
        var items: [NSPasteboardItem] = []
        for representations in contents {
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
        let count = pasteboard.clearContents()
        return pasteboard.writeObjects(items) ? count : nil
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
