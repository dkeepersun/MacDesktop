import AppKit

@MainActor public final class SystemClipboard: Clipboard {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func readContents() -> [ClipboardFormat: Data] {
        guard let types = pasteboard.types, !types.contains(.fileURL) else { return [:] }
        var contents: [ClipboardFormat: Data] = [:]
        for format in ClipboardFormat.allCases where types.contains(format.pasteboardType) {
            if format == .plainText {
                contents[format] = pasteboard.string(forType: .string).map { Data($0.utf8) }
            } else {
                contents[format] = pasteboard.data(forType: format.pasteboardType)
            }
        }
        return contents
    }

    public func writeContents(_ contents: [ClipboardFormat: Data]) -> Int? {
        guard !contents.isEmpty else { return nil }
        let item = NSPasteboardItem()
        for format in ClipboardFormat.allCases {
            guard let data = contents[format] else { continue }
            if format == .plainText {
                guard let text = String(data: data, encoding: .utf8),
                      item.setString(text, forType: .string) else { return nil }
            } else {
                guard item.setData(data, forType: format.pasteboardType) else { return nil }
            }
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { return nil }
        return pasteboard.changeCount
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
