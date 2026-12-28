import AppKit
import ControllerCore
import SwiftUI
import Testing
import TestSupport

/// Renders a view off screen, light and dark, into `.build/ui-snapshots` at the repository root (DKS-516).
///
/// Nothing reaches the screen: the window is never ordered in, the app is never activated, and the window only
/// claims to be key so controls draw as they do in the front window. Each snapshot checks that it rendered, that
/// its size is reasonable, and that no text was cut short; it does not compare pixels.
@MainActor enum Snapshot {
    enum Chrome {
        /// Only the content, for menu bar panels, sheets and popovers.
        case none
        /// A titled window with this title, like the app shows it.
        case window(String, resizable: Bool = false)
    }

    static let directory: URL = {
        // Tests/UISnapshotTests/Snapshot.swift → the repository root, five levels up.
        var root = URL(filePath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appending(path: ".build/ui-snapshots", directoryHint: .isDirectory)
    }()

    /// Every name rendered in this run, so the overview sheets know what exists.
    private(set) static var rendered: [String] = []

    /// Renders `content` as `<name>-light.png` and `<name>-dark.png`. With `size`, the content gets exactly that
    /// size, like a window the user sized; without it, the size it asks for, like a window that fits its content.
    ///
    /// `knownCutShort` lists the beginnings of texts the screen cuts short on purpose, or that the review
    /// (DKS-516) already reported; the check skips them.
    static func take<Content: View>(
        _ name: String, _ chrome: Chrome = .none, size: CGSize? = nil, knownCutShort: [String] = [],
        settle: Duration = .milliseconds(60), sourceLocation: SourceLocation = #_sourceLocation,
        @ViewBuilder _ content: () -> Content
    ) async throws {
        let view = content()
        try await oneAtATime {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                // Without a window, the content needs its own background, or dark text sits on nothing.
                let hosting = NSHostingView(rootView: view
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.controlActiveState, .key)
                    .environment(\.locale, Locale(identifier: "zh-Hans")))
                // A window shows the content's toolbar, as the app's window does (DKS-544).
                if case .window = chrome { hosting.sceneBridgingOptions = [.toolbars] }
                try await render(name, appearance: appearance, chrome: chrome, size: size, settle: settle,
                                 checksText: appearance == .aqua, knownCutShort: knownCutShort,
                                 sourceLocation: sourceLocation) { hosting }
            }
        }
    }

    /// Renders a window the app builds itself, such as the session window, with its title bar.
    static func take(
        _ name: String, knownCutShort: [String] = [], settle: Duration = .milliseconds(60),
        sourceLocation: SourceLocation = #_sourceLocation, window makeWindow: (NSAppearance.Name) -> NSWindow
    ) async throws {
        try await oneAtATime {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let window = makeWindow(appearance)
                try await write(window: window, content: try #require(window.contentView), name: name,
                                appearance: appearance, settle: settle, checksText: appearance == .aqua,
                                knownCutShort: knownCutShort, sourceLocation: sourceLocation)
            }
        }
    }

    /// The last rendering started; the next one waits for it.
    private static var lastRendering: Task<Void, Never>?

    /// Renders one screen at a time, also across the suites, which run in parallel: SwiftUI moves the keyboard
    /// focus only in one of the windows that all claim to be key (DKS-542). Not reentrant: `body` must not render.
    /// The session window's input checks use it too, for the same reason (DKS-545).
    static func oneAtATime<T>(_ body: () async throws -> T) async throws -> T {
        let previous = lastRendering
        let done = AsyncStream<Void>.makeStream()
        lastRendering = Task { for await _ in done.stream {} }
        defer { done.continuation.finish() }
        await previous?.value
        return try await body()
    }

    /// Renders an alert the app builds itself, such as `HostSignOut.makeAlert()` (DKS-585), as `NSAlert` lays it out,
    /// with the app's icon. Its panel's content moves into a window that draws as the front one.
    static func takeAlert(
        _ name: String, app: String, sourceLocation: SourceLocation = #_sourceLocation,
        _ makeAlert: () -> NSAlert
    ) async throws {
        try await take(name, sourceLocation: sourceLocation) { _ in
            let alert = makeAlert()
            alert.icon = appIcon(app)
            alert.layout()
            let panel = alert.window
            let content = panel.contentView
            let size = content?.frame.size ?? panel.frame.size
            panel.contentView = nil
            let window = SnapshotWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                                        backing: .buffered, defer: true)
            let background = WindowBackground(frame: CGRect(origin: .zero, size: size))
            if let content {
                content.frame = background.bounds
                background.addSubview(content)
            }
            window.contentView = background
            return window
        }
    }

    /// The icon of `Host` or `Controller` from its asset catalog; the test process has none of its own.
    static func appIcon(_ app: String) -> NSImage? {
        var icons = directory.deletingLastPathComponent().deletingLastPathComponent()
        icons.append(path: "macOS/\(app)/Assets.xcassets/AppIcon.appiconset")
        let image = NSImage(size: NSSize(width: 128, height: 128))
        for file in ["icon-128.png", "icon-256.png"] {
            guard let rep = NSImageRep(contentsOf: icons.appending(path: file)) else { continue }
            rep.size = image.size
            image.addRepresentation(rep)
        }
        return image.representations.isEmpty ? nil : image
    }

    /// What a screen holds, read from the accessibility tree after it rendered in a window like `take` uses, for
    /// checks beyond the picture (DKS-542).
    struct Contents {
        let texts: [Accessibility.StaticText]
        let fields: [Accessibility.Field]
        let controls: [Accessibility.Control]
        /// The headings, such as the section titles of a grouped form, top to bottom (DKS-546).
        let headings: [String]
        /// The column titles of each table, and how many rows it has. A SwiftUI `Table` is an `NSTableView` that
        /// the accessibility tree read here does not reach, so they come from the view hierarchy.
        let tables: [(columns: [String], rows: Int)]
        /// The placeholder and the text of the field that has the keyboard focus.
        let focusedPlaceholder: String?
        let focusedValue: String?
        /// The labels of the window's toolbar items, which the content puts there with `toolbar` (DKS-544).
        let toolbarItems: [String]

        /// Buttons, including those in the link style, which report themselves as links (DKS-543).
        var buttons: [String] { controls.filter { $0.role == .button || $0.role == .link }.map(\.title) }
        var checkBoxes: [String] { controls.filter { $0.role == .checkBox }.map(\.title) }
        /// Pop-up and pull-down menus, such as a card's 「…」 (DKS-544).
        var menus: [String] { controls.filter { $0.role == .popUpButton || $0.role == .menuButton }.map(\.title) }

        func text(_ value: String) -> Accessibility.StaticText? { texts.first { $0.value == value } }
        func contains(_ value: String) -> Bool { text(value) != nil }
        func button(_ title: String) -> Accessibility.Control? {
            controls.first { $0.is(.button, named: title) }
        }
    }

    /// A control the test presses through the accessibility tree, the way VoiceOver does (DKS-546): the first one
    /// in tree order with this role and label (or title).
    struct Press {
        let role: NSAccessibility.Role
        let label: String

        static func button(_ label: String) -> Self { Self(role: .button, label: label) }
        static func checkBox(_ label: String) -> Self { Self(role: .checkBox, label: label) }
    }

    /// `waitsForFocus: false` for a screen where no field takes the focus, which would otherwise wait the full
    /// few seconds for one. `pressing` presses these controls in order before reading the screen.
    static func contents<Content: View>(
        settle: Duration = .milliseconds(60), waitsForFocus: Bool = true, pressing presses: [Press] = [],
        sourceLocation: SourceLocation = #_sourceLocation, @ViewBuilder _ content: () -> Content
    ) async throws -> Contents {
        let view = content()
        return try await oneAtATime {
            try await inspect(view, settle: settle, waitsForFocus: waitsForFocus, presses: presses,
                              sourceLocation: sourceLocation)
        }
    }

    private static func inspect(
        _ view: some View, settle: Duration, waitsForFocus: Bool, presses: [Press], sourceLocation: SourceLocation
    ) async throws -> Contents {
        Accessibility.enable()
        let hosting = NSHostingView(rootView: view
            .environment(\.controlActiveState, .key)
            .environment(\.locale, Locale(identifier: "zh-Hans")))
        hosting.sceneBridgingOptions = [.toolbars]
        let window = SnapshotWindow(contentRect: CGRect(origin: .zero, size: hosting.fittingSize),
                                    styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: settle)
        hosting.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        for press in presses {
            let control = try #require(Accessibility.control(press.role, press.label, in: hosting),
                                       "没有可以按的「\(press.label)」", sourceLocation: sourceLocation)
            #expect(control.element.accessibilityPerformPress?() == true, "「\(press.label)」按不下去",
                    sourceLocation: sourceLocation)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: settle)
            hosting.layoutSubtreeIfNeeded()
        }
        // A focused field edits in the window's field editor, whose delegate is the field. SwiftUI moves the focus
        // a moment after the view appeared; a loaded runner gets a few seconds.
        var focused: NSTextField?
        for _ in 0..<(waitsForFocus ? 200 : 1) {
            let responder = window.firstResponder
            focused = (responder as? NSTextView)?.delegate as? NSTextField ?? responder as? NSTextField
            if focused != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        return Contents(texts: Accessibility.staticTexts(in: hosting),
                        fields: Accessibility.fields(in: hosting),
                        controls: Accessibility.controls(in: hosting), headings: Accessibility.headings(in: hosting),
                        tables: tables(in: hosting),
                        focusedPlaceholder: focused?.placeholderString, focusedValue: focused?.stringValue,
                        toolbarItems: window.toolbar?.items.map(\.label) ?? [])
    }

    private static func tables(in view: NSView) -> [(columns: [String], rows: Int)] {
        if let table = view as? NSTableView {
            return [(table.tableColumns.map(\.title), table.numberOfRows)]
        }
        return view.subviews.flatMap { tables(in: $0) }
    }

    private static func render(
        _ name: String, appearance: NSAppearance.Name, chrome: Chrome, size: CGSize?, settle: Duration,
        checksText: Bool, knownCutShort: [String], sourceLocation: SourceLocation, hosting: () -> NSView
    ) async throws {
        let content = hosting()
        let fitting = content.fittingSize
        #expect(fitting.width > 0 && fitting.height > 0, "\(name) 没有内容", sourceLocation: sourceLocation)
        let contentSize = size ?? fitting
        let style: NSWindow.StyleMask = switch chrome {
        case .none: [.borderless]
        case let .window(_, resizable): resizable ? [.titled, .closable, .miniaturizable, .resizable]
                                                  : [.titled, .closable, .miniaturizable]
        }
        let window = SnapshotWindow(contentRect: CGRect(origin: .zero, size: contentSize), styleMask: style,
                                    backing: .buffered, defer: true)
        if case let .window(title, _) = chrome { window.title = title }
        window.contentView = content
        try await write(window: window, content: content, name: name, appearance: appearance, settle: settle,
                        checksText: checksText, knownCutShort: knownCutShort, sourceLocation: sourceLocation)
    }

    private static func write(
        window: NSWindow, content: NSView, name: String, appearance: NSAppearance.Name, settle: Duration,
        checksText: Bool, knownCutShort: [String], sourceLocation: SourceLocation
    ) async throws {
        Accessibility.enable()
        window.appearance = NSAppearance(named: appearance)
        window.isReleasedWhenClosed = false
        content.layoutSubtreeIfNeeded()
        // Lets `onAppear`, `task` and the AppKit controls inside SwiftUI settle.
        try await Task.sleep(for: settle)
        content.layoutSubtreeIfNeeded()
        let canvas = window.styleMask.contains(.titled) ? content.superview ?? content : content
        let bounds = canvas.bounds
        #expect((120...2400).contains(bounds.width) && (40...1600).contains(bounds.height),
                "\(name) 的尺寸 \(bounds.size) 不合理", sourceLocation: sourceLocation)

        let scale = 2.0
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = bounds.size
        try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            canvas.cacheDisplay(in: bounds, to: bitmap)
        }
        #expect(distinctColors(in: bitmap) > 8, "\(name) 渲染出来是空白的", sourceLocation: sourceLocation)

        if checksText {
            for text in Accessibility.staticTexts(in: content)
            where text.isCutShort && !knownCutShort.contains(where: text.value.hasPrefix) {
                Issue.record("\(name) 的文字被截断：「\(text.value)」只有 \(Int(text.frame.width))×\(Int(text.frame.height)) pt",
                             sourceLocation: sourceLocation)
            }
        }
        checkContrast(name, appearance: appearance, window: window, content: content, bitmap: bitmap,
                      sourceLocation: sourceLocation)

        let suffix = appearance == .darkAqua ? "dark" : "light"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appending(path: "\(name)-\(suffix).png"))
        if suffix == "light" { rendered.append(name) }
        window.contentView = nil
    }

    /// The screens whose texts must read at WCAG AA (DKS-548 I1, I2): every text of the settings, setup and sign-in
    /// windows, and on the main window the host cards' status labels.
    static func checksContrast(_ name: String, _ text: Accessibility.StaticText) -> Bool {
        if ["host-setup-", "host-settings-", "controller-settings-", "controller-signin-"].contains(where: name.hasPrefix) {
            return true
        }
        return name.hasPrefix("controller-main-")
            && (HostCardStatus.Label(rawValue: text.value) != nil || text.value.hasSuffix(HostCardStatus.inUseSuffix))
    }

    /// Each text's colour, blended over the colour most of its frame has in the picture, against that colour: at least
    /// 4.5:1, or 3:1 for large text.
    private static func checkContrast(
        _ name: String, appearance: NSAppearance.Name, window: NSWindow, content: NSView, bitmap: NSBitmapImageRep,
        sourceLocation: SourceLocation
    ) {
        let mode = appearance == .darkAqua ? "深色" : "浅色"
        // An `NSColor` a text reports resolves in the current appearance: the window's.
        var texts: [Accessibility.StaticText] = []
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            texts = Accessibility.staticTexts(in: content)
        }
        for text in texts where checksContrast(name, text) {
            // Scrolled out of the picture: nothing to see. A text without a colour would pass unmeasured.
            guard let background = dominantColor(of: text.frame, in: window, bitmap: bitmap) else { continue }
            guard !text.colors.isEmpty else {
                Issue.record("\(name)（\(mode)）的「\(text.value)」读不出颜色", sourceLocation: sourceLocation)
                continue
            }
            let needed = text.isLarge ? 3.0 : Contrast.bodyText
            for color in text.colors {
                let ratio = Contrast.ratio(color, on: background)
                if ratio < needed {
                    let measured = String(format: "%.2f", ratio)
                    Issue.record("\(name)（\(mode)）的「\(text.value)」对比度只有 \(measured):1，要 \(needed):1",
                                 sourceLocation: sourceLocation)
                }
            }
        }
    }

    /// The colour most pixels of `frame` (screen coordinates, y up, as the accessibility tree reports it) have in the
    /// picture of `window`: the background, since a text's strokes cover a small part of its frame.
    private static func dominantColor(of frame: CGRect, in window: NSWindow, bitmap: NSBitmapImageRep) -> CGColor? {
        let scale = Double(bitmap.pixelsWide) / window.frame.width
        let left = Int((frame.minX - window.frame.minX) * scale), top = Int((window.frame.maxY - frame.maxY) * scale)
        let right = Int((frame.maxX - window.frame.minX) * scale), bottom = Int((window.frame.maxY - frame.minY) * scale)
        var counts: [UInt32: (count: Int, color: NSColor)] = [:]
        for y in stride(from: max(0, top), to: min(bitmap.pixelsHigh, bottom), by: 1) {
            for x in stride(from: max(0, left), to: min(bitmap.pixelsWide, right), by: 1) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let key = UInt32(color.redComponent * 255) << 16 | UInt32(color.greenComponent * 255) << 8
                    | UInt32(color.blueComponent * 255)
                counts[key, default: (0, color)].count += 1
            }
        }
        return counts.values.max { $0.count < $1.count }?.color.cgColor
    }

    /// Counts colours on a coarse grid: a blank or single-colour picture has one or two.
    private static func distinctColors(in bitmap: NSBitmapImageRep) -> Int {
        var colors = Set<UInt32>()
        let step = max(1, min(bitmap.pixelsWide, bitmap.pixelsHigh) / 60)
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: step) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: step) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let r = UInt32(color.redComponent * 31), g = UInt32(color.greenComponent * 31)
                let b = UInt32(color.blueComponent * 31), a = UInt32(color.alphaComponent * 7)
                colors.insert(r << 13 | g << 8 | b << 3 | a)
            }
        }
        return colors.count
    }
}

/// The window's background colour, which a borderless window does not draw into a cached image.
final class WindowBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

/// Claims to be the key window of the active app, so controls, default buttons and the title bar draw as in
/// the front window, without ever being ordered in.
final class SnapshotWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
    @objc func _hasMainAppearance() -> Bool { true }
    @objc func _hasActiveControls() -> Bool { true }
    @objc func hasKeyAppearance() -> Bool { true }
    @objc func hasMainAppearance() -> Bool { true }
}

/// SwiftUI builds its accessibility tree only for an assistive app; the snapshots read the texts from it.
@MainActor enum Accessibility {
    struct StaticText {
        /// What the text shows. A row combined into one element (`accessibilityElement(children: .combine)`)
        /// joins its texts with 「, 」, about as wide as the spacing between them on screen.
        let value: String
        let frame: CGRect
        /// The font SwiftUI reports for the text (`AXFont` in its attributed string), when it reports one.
        let font: NSFont?
        /// The colours SwiftUI reports for the text's runs (`AXForegroundColor`), with their alpha (DKS-548).
        var colors: [CGColor] = []

        /// Large text needs 3:1 rather than 4.5:1: 18 pt, or 14 pt bold.
        var isLarge: Bool {
            guard let font else { return false }
            let bold = font.fontDescriptor.symbolicTraits.contains(.bold)
                || ["Bold", "Semibold", "Heavy", "Black"].contains { font.fontName.hasSuffix($0) }
            return font.pointSize >= 18 || (bold && font.pointSize >= 14)
        }

        /// Whether the text needs more lines than its frame holds: it is wrapped at the frame's width in its own
        /// font. A little slack absorbs the narrower Chinese punctuation SwiftUI sets.
        var isCutShort: Bool {
            guard frame.width >= 1, frame.height >= 1, !value.isEmpty else { return false }
            if let font { return neededLines(font) > linesInFrame(font) }
            // No font reported: try the system text sizes whose line height matches the frame, in the regular
            // weight; the text is cut short only if it needs more room at every size that matches.
            var matched = false
            for pointSize in [10.0, 11, 12, 13, 15, 17, 20, 22, 26] {
                let font = NSFont.systemFont(ofSize: pointSize)
                let lines = frame.height / Self.lineHeight(font)
                guard lines.rounded() >= 1, abs(lines - lines.rounded()) * Self.lineHeight(font) <= 2 else { continue }
                matched = true
                if neededLines(font) <= linesInFrame(font) { return false }
            }
            return matched
        }

        private static func lineHeight(_ font: NSFont) -> Double {
            (font.ascender - font.descender + font.leading).rounded(.up)
        }

        private func linesInFrame(_ font: NSFont) -> Int {
            max(1, Int((frame.height / Self.lineHeight(font)).rounded()))
        }

        /// The lines the text needs when it wraps at the frame's width.
        private func neededLines(_ font: NSFont) -> Int {
            let text = value as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: font]
            let line = text.size(withAttributes: attributes).height
            let wrapped = text.boundingRect(with: CGSize(width: frame.width * 1.02 + 1, height: .greatestFiniteMagnitude),
                                            options: [.usesLineFragmentOrigin], attributes: attributes).height
            return max(1, Int((wrapped / line).rounded()))
        }
    }

    private static var enabled = false
    /// What the apps put before a text in its accessibility label: SwiftUI reports the label as the value.
    private static let labelPrefixes = ["出错："]

    static func enable() {
        guard !enabled else { return }
        enabled = true
        _ = NSApplication.shared
        NSApp.perform(Selector(("accessibilitySetValue:forAttribute:")), with: NSNumber(value: true),
                      with: "AXEnhancedUserInterface")
        NSApp.perform(Selector(("accessibilitySetValue:forAttribute:")), with: NSNumber(value: true),
                      with: "AXManualAccessibility")
    }

    static func staticTexts(in view: NSView) -> [StaticText] {
        var texts: [StaticText] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ element: Any, depth: Int) {
            let object = element as AnyObject
            guard depth < 60, visited.insert(ObjectIdentifier(object)).inserted else { return }
            let role: NSAccessibility.Role? = object.accessibilityRole?() ?? nil
            let anyValue: Any? = object.accessibilityValue?() ?? nil
            let label: String? = object.accessibilityLabel?() ?? nil
            // A text with its own accessibility label reports the label, not what it shows.
            if role == .staticText, label?.isEmpty ?? true, var value = anyValue as? String,
               let frame = object.accessibilityFrame?() {
                let range = NSRange(location: 0, length: (value as NSString).length)
                let attributed: NSAttributedString? = object.accessibilityAttributedString?(for: range) ?? nil
                for prefix in labelPrefixes where value.hasPrefix(prefix) { value.removeFirst(prefix.count) }
                texts.append(StaticText(value: value, frame: frame, font: attributed.flatMap(font(of:)),
                                        colors: attributed.map(colors(of:)) ?? []))
            }
            for child in (object.accessibilityChildren?() ?? nil) ?? [] { walk(child, depth: depth + 1) }
        }
        walk(view, depth: 0)
        return texts
    }

    /// A text field or secure field: what VoiceOver calls it, what it shows while empty, and what it holds.
    struct Field: Equatable, CustomStringConvertible {
        let label: String
        let placeholder: String
        let value: String
        /// In screen coordinates, y up; not compared.
        var frame: CGRect = .zero

        static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.label, lhs.placeholder, lhs.value) == (rhs.label, rhs.placeholder, rhs.value)
        }

        var description: String { "\(label)「\(placeholder)」=「\(value)」" }
    }

    static func fields(in view: NSView) -> [Field] {
        elements(in: view).compactMap { object in
            let role: NSAccessibility.Role? = object.accessibilityRole?() ?? nil
            guard role == .textField else { return nil }
            let label: String = (object.accessibilityLabel?() ?? nil) ?? ""
            let placeholder: String = (object.accessibilityPlaceholderValue?() ?? nil) ?? ""
            let value: Any? = object.accessibilityValue?() ?? nil
            let frame: CGRect = object.accessibilityFrame?() ?? .zero
            return Field(label: label, placeholder: placeholder, value: value as? String ?? "", frame: frame)
        }
    }

    static func headings(in view: NSView) -> [String] {
        elements(in: view).compactMap { object in
            let role: NSAccessibility.Role? = object.accessibilityRole?() ?? nil
            guard role == NSAccessibility.Role(rawValue: "AXHeading") else { return nil }
            let label: String? = object.accessibilityLabel?() ?? nil
            return label
        }
    }

    static func progressLabels(in view: NSView) -> [String] {
        elements(in: view).compactMap { object in
            let role: NSAccessibility.Role? = object.accessibilityRole?() ?? nil
            guard role == .progressIndicator else { return nil }
            return (object.accessibilityLabel?() ?? nil) ?? ""
        }
    }

    /// A button or a checkbox: what VoiceOver calls it, and where it is (screen coordinates, y up).
    struct Control {
        let role: NSAccessibility.Role
        /// The label, or the title without one.
        let title: String
        let frame: CGRect
        /// The element itself, to press it.
        let element: AnyObject
        /// Both its label and its title, either of which a test may name it by.
        fileprivate let names: Set<String>

        func `is`(_ role: NSAccessibility.Role, named name: String) -> Bool {
            self.role == role && names.contains(name)
        }
    }

    static func controls(in view: NSView) -> [Control] {
        elements(in: view).compactMap { object in
            let role: NSAccessibility.Role? = object.accessibilityRole?() ?? nil
            guard let role, [.button, .link, .checkBox, .popUpButton, .menuButton].contains(role) else { return nil }
            let label: String? = object.accessibilityLabel?() ?? nil
            // A menu's title can be an attributed string, which does not bridge to `String`: menus go by their label.
            let isMenu = role == .popUpButton || role == .menuButton
            let title: String? = isMenu ? nil : object.accessibilityTitle?() ?? nil
            guard let name = label.flatMap({ $0.isEmpty ? nil : $0 }) ?? title else { return nil }
            return Control(role: role, title: name, frame: object.accessibilityFrame?() ?? .zero, element: object,
                           names: Set([label, title].compactMap { $0 }))
        }
    }

    /// The first control in tree order with this role, named by its label or its title.
    static func control(_ role: NSAccessibility.Role, _ name: String, in view: NSView) -> Control? {
        controls(in: view).first { $0.is(role, named: name) }
    }

    /// The tree from `view`, and also from each cell of an `NSTableView` under it: the tree SwiftUI reports stops
    /// at a `Table`, whose rows are AppKit's (DKS-546).
    private static func elements(in view: NSView) -> [AnyObject] {
        var elements: [AnyObject] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ element: Any, depth: Int) {
            let object = element as AnyObject
            guard depth < 60, visited.insert(ObjectIdentifier(object)).inserted else { return }
            elements.append(object)
            for child in (object.accessibilityChildren?() ?? nil) ?? [] { walk(child, depth: depth + 1) }
        }
        func tables(in view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap { tables(in: $0) }
        }
        walk(view, depth: 0)
        for table in tables(in: view) {
            for row in 0..<table.numberOfRows {
                for column in 0..<table.numberOfColumns {
                    if let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) { walk(cell, depth: 0) }
                }
            }
        }
        return elements
    }

    /// SwiftUI's texts report `AXForegroundColor`; a text AppKit draws for SwiftUI, such as a `LabeledContent` value
    /// in a form, reports its `NSColor` as `foregroundColor` instead.
    private static func colors(of text: NSAttributedString) -> [CGColor] {
        var colors: [CGColor] = []
        let range = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(NSAttributedString.Key("AXForegroundColor"), in: range) { value, _, _ in
            if let value, CFGetTypeID(value as CFTypeRef) == CGColor.typeID {
                colors.append(value as! CGColor)
            }
        }
        text.enumerateAttribute(.foregroundColor, in: range) { value, _, _ in
            if let color = value as? NSColor { colors.append(color.cgColor) }
        }
        return colors
    }

    /// The largest font in the text's `AXFont` runs, as the system font of that size and weight.
    private static func font(of text: NSAttributedString) -> NSFont? {
        var largest: NSFont?
        let key = NSAttributedString.Key("AXFont")
        text.enumerateAttribute(key, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let description = value as? [String: Any], let size = description["AXFontSize"] as? Double else { return }
            let name = description["AXFontName"] as? String ?? ""
            let font = NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size, weight: weight(named: name))
            if font.pointSize > largest?.pointSize ?? 0 { largest = font }
        }
        return largest
    }

    private static func weight(named name: String) -> NSFont.Weight {
        let weights: [(String, NSFont.Weight)] = [("Black", .black), ("Heavy", .heavy), ("Bold", .bold),
                                                  ("Semibold", .semibold), ("Medium", .medium), ("Light", .light)]
        return weights.first { name.hasSuffix($0.0) }?.1 ?? .regular
    }
}
