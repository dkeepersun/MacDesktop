import AppKit

@MainActor public final class SystemClipboardText: ClipboardText {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    public func readText() -> String? {
        guard let types = pasteboard.types, types.contains(.string), !types.contains(.fileURL) else { return nil }
        return pasteboard.string(forType: .string)
    }

    public func writeText(_ text: String) -> Int? {
        let count = pasteboard.declareTypes([.string], owner: nil)
        return pasteboard.setString(text, forType: .string) ? count : nil
    }
}
