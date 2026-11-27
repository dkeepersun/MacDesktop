import AppKit

@MainActor public final class SystemClipboard: Clipboard {
    private let pasteboard: NSPasteboard
    private let reader: ClipboardReader

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        let name = pasteboard.name
        reader = ClipboardReader {
            guard let items = NSPasteboard(name: name).pasteboardItems else { return nil }
            let declared = items.map { (item: $0, types: $0.types) }
            guard !declared.contains(where: { $0.types.contains(.fileURL) }) else { return [] }
            return declared.map { item, types in
                types.compactMap { type in
                    guard let format = ClipboardFormat.allCases.first(where: { $0.pasteboardType == type }) else { return nil }
                    return (format, {
                        format == .plainText ? item.string(forType: type).map { Data($0.utf8) } : item.data(forType: type)
                    })
                }
            }
        }
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func readContents(maximumBytes: Int, completion: @escaping @MainActor (ClipboardSnapshot) -> Void) {
        reader.readContents(maximumBytes: maximumBytes, completion: completion)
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

package struct ClipboardReader: Sendable {
    package typealias Representation = (format: ClipboardFormat, read: () -> Data?)
    private let loadItems: @Sendable () -> [[Representation]]?
    private let queue = DispatchQueue(label: "mac-desktop.clipboard-reader", qos: .utility)

    package init(loadItems: @escaping @Sendable () -> [[Representation]]?) {
        self.loadItems = loadItems
    }

    @MainActor package func readContents(
        maximumBytes: Int, completion: @escaping @MainActor (ClipboardSnapshot) -> Void
    ) {
        // An AppKit provider can block while another process prepares a promised representation.
        queue.async {
            let snapshot = autoreleasepool { self.snapshot(maximumBytes: maximumBytes) }
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    private func snapshot(maximumBytes: Int) -> ClipboardSnapshot {
        guard let items = loadItems() else { return .readFailed }
        var contents: ClipboardContents = []
        var remaining = maximumBytes
        for item in items {
            var representations: [ClipboardRepresentation] = []
            for entry in item {
                guard let data = entry.read() else { return .readFailed }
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
