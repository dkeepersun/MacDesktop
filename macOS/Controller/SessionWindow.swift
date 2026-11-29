import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

enum SessionZoom: String, CaseIterable {
    case fit = "适应窗口"
    case original = "原始大小"
}

@MainActor @Observable
final class SessionPresentation {
    var zoom = SessionZoom.fit
    var showsStatistics = false
    var showsKeyboardPermissions = false
    var fullScreenTopInset: CGFloat?
    var showsToolbar: Bool {
        didSet { defaults.set(showsToolbar, forKey: Self.toolbarVisibilityKey) }
    }
    var toolbarPlacement: SessionToolbarPlacement {
        didSet { defaults.set(toolbarPlacement.preference, forKey: Self.toolbarPlacementKey) }
    }

    static let toolbarDefaultKey = "sessionToolbarVisibleByDefault"
    private static let toolbarVisibilityKey = "sessionWindowToolbarVisible"
    private static let toolbarPlacementKey = "sessionWindowToolbarPlacement"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsToolbar = defaults.object(forKey: Self.toolbarVisibilityKey) as? Bool
            ?? defaults.object(forKey: Self.toolbarDefaultKey) as? Bool ?? true
        toolbarPlacement = SessionToolbarPlacement(preference: defaults.dictionary(forKey: Self.toolbarPlacementKey))
    }

    static func setToolbarDefault(_ isVisible: Bool, defaults: UserDefaults = .standard) {
        defaults.set(isVisible, forKey: toolbarDefaultKey)
        defaults.removeObject(forKey: toolbarVisibilityKey)
    }

    var isFullScreen: Bool { fullScreenTopInset != nil }
    var effectiveZoom: SessionZoom { isFullScreen ? .fit : zoom }
}

@MainActor
class SessionWindow: NSWindow, NSWindowDelegate {
    let presentation: SessionPresentation
    var onKeyChanged: (Bool) -> Void = { _ in }
    private let controller: ControllerSessionEngine
    private var transitioningFullScreen = false

    init(contentRect: CGRect, controller: ControllerSessionEngine, defaults: UserDefaults = .standard) {
        self.controller = controller
        presentation = SessionPresentation(defaults: defaults)
        super.init(contentRect: contentRect, styleMask: [.titled, .closable, .miniaturizable,
                                                         .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        title = "会话"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton] {
            standardWindowButton(button)?.isHidden = true
        }
        isReleasedWhenClosed = false
        isRestorable = false
        tabbingMode = .disallowed
        backgroundColor = .black
        collectionBehavior.insert(.fullScreenPrimary)
        contentMinSize = CGSize(width: 320, height: 180)
        delegate = self
        controller.handleSessionShortcut = { [weak self] shortcut in
            guard let self, isKeyWindow else { return false }
            return perform(shortcut)
        }
    }

    func installContent<Content: View>(_ content: Content) {
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        contentView = hosting
    }

    override func toggleFullScreen(_ sender: Any?) {
        guard !transitioningFullScreen, screen != nil else { return }
        super.toggleFullScreen(sender)
    }

    // AppKit leaves a native Space on Esc. In a session Esc belongs to the
    // host, so only the green button, ⌃⌘F and the menu leave full screen.
    override func cancelOperation(_ sender: Any?) {
        if !styleMask.contains(.fullScreen) { super.cancelOperation(sender) }
    }

    @discardableResult func perform(_ shortcut: SessionLocalShortcut) -> Bool {
        switch shortcut {
        case .fullScreen: toggleFullScreen(nil)
        case .toolbar: presentation.showsToolbar.toggle()
        case .disconnect:
            guard controller.state.active else { return false }
            Task { await controller.disconnect() }
        }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let flags = event.cgEvent?.flags,
           let code = KeyboardCode.code(for: event.keyCode),
           let shortcut = SessionLocalShortcut(physicalCode: code, flags: flags),
           event.isARepeat || perform(shortcut) {
            return
        }
        super.sendEvent(event)
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        proposed.subtracting([.hideDock, .hideMenuBar, .autoHideToolbar])
            .union([.fullScreen, .autoHideDock, .autoHideMenuBar])
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        transitioningFullScreen = true
        presentation.showsKeyboardPermissions = false
        presentation.showsStatistics = false
        presentation.fullScreenTopInset = max(28, screen?.safeAreaInsets.top ?? 0)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        transitioningFullScreen = false
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        transitioningFullScreen = false
        presentation.fullScreenTopInset = nil
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = false
        presentation.fullScreenTopInset = nil
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        transitioningFullScreen = false
    }

    func windowDidBecomeKey(_ notification: Notification) { onKeyChanged(true) }
    func windowDidResignKey(_ notification: Notification) { onKeyChanged(false) }
}

struct SessionToolbarPlacement {
    enum Edge: String, CaseIterable {
        case top, left, bottom, right

        var isVertical: Bool { self == .left || self == .right }
    }

    var edge: Edge
    var fraction: CGFloat

    init(preference: [String: Any]?) {
        edge = (preference?["edge"] as? String).flatMap(Edge.init(rawValue:)) ?? .top
        let saved = CGFloat((preference?["fraction"] as? NSNumber)?.doubleValue ?? 0.5)
        fraction = saved.isFinite ? min(1, max(0, saved)) : 0.5
    }

    init(snapping point: CGPoint, in size: CGSize) {
        let distances: [(Edge, CGFloat)] = [
            (.top, point.y), (.left, point.x), (.bottom, size.height - point.y), (.right, size.width - point.x),
        ]
        edge = distances.min(by: { $0.1 < $1.1 })?.0 ?? .top
        let (position, length) = edge.isVertical ? (point.y, size.height) : (point.x, size.width)
        fraction = length > 0 ? min(1, max(0, position / length)) : 0.5
    }

    var preference: [String: Any] { ["edge": edge.rawValue, "fraction": Double(fraction)] }

    var handleSize: CGSize {
        edge.isVertical ? CGSize(width: 12, height: 54) : CGSize(width: 54, height: 12)
    }

    func handleCenter(in size: CGSize, fullScreenTopInset: CGFloat?) -> CGPoint {
        let inset: CGFloat = 6
        let x = min(max(fraction * size.width, handleSize.width / 2 + inset), size.width - handleSize.width / 2 - inset)
        let top = handleSize.height / 2 + inset + (fullScreenTopInset ?? 0)
        let y = min(max(fraction * size.height, top), size.height - handleSize.height / 2 - inset)
        return switch edge {
        case .top: CGPoint(x: x, y: top)
        case .left: CGPoint(x: handleSize.width / 2 + inset, y: y)
        case .bottom: CGPoint(x: x, y: size.height - handleSize.height / 2 - inset)
        case .right: CGPoint(x: size.width - handleSize.width / 2 - inset, y: y)
        }
    }

    func panelCenter(nextTo handle: CGPoint, panel: CGSize, in size: CGSize) -> CGPoint {
        let gap: CGFloat = 4
        let dx = (handleSize.width + panel.width) / 2 + gap
        let dy = (handleSize.height + panel.height) / 2 + gap
        let center = switch edge {
        case .top: CGPoint(x: handle.x, y: handle.y + dy)
        case .left: CGPoint(x: handle.x + dx, y: handle.y)
        case .bottom: CGPoint(x: handle.x, y: handle.y - dy)
        case .right: CGPoint(x: handle.x - dx, y: handle.y)
        }
        return CGPoint(x: min(max(center.x, panel.width / 2), size.width - panel.width / 2),
                       y: min(max(center.y, panel.height / 2), size.height - panel.height / 2))
    }
}

struct SessionToolbarHandle: NSViewRepresentable {
    let controls: NSHashTable<NSView>
    let hover: (Bool) -> Void
    let drag: (CGPoint?) -> Void
    let drop: (CGPoint) -> Void
    let expand: () -> Void

    func makeNSView(context: Context) -> Handle {
        let view = Handle()
        controls.add(view)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel("会话工具栏把手")
        return view
    }

    func updateNSView(_ view: Handle, context: Context) {
        view.hover = hover
        view.drag = drag
        view.drop = drop
        view.expand = expand
    }

    final class Handle: NSView {
        var hover: (Bool) -> Void = { _ in }
        var drag: (CGPoint?) -> Void = { _ in }
        var drop: (CGPoint) -> Void = { _ in }
        var expand: () -> Void = {}
        private var dragOrigin: CGPoint?
        private var dragging = false

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override init(frame: CGRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow,
                                                                 .inVisibleRect, .enabledDuringMouseDrag],
                                           owner: self, userInfo: nil))
        }

        required init?(coder: NSCoder) { nil }

        override func mouseEntered(with event: NSEvent) { hover(true) }
        override func mouseExited(with event: NSEvent) { hover(false) }
        override func rightMouseDown(with event: NSEvent) {}
        override func rightMouseUp(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func otherMouseUp(with event: NSEvent) {}

        override func accessibilityPerformPress() -> Bool {
            expand()
            return true
        }

        override func mouseDown(with event: NSEvent) {
            dragOrigin = event.locationInWindow
            expand()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin = dragOrigin else { return }
            let location = event.locationInWindow
            guard dragging || hypot(location.x - origin.x, location.y - origin.y) >= 3 else { return }
            dragging = true
            drag(point(inContent: event))
        }

        override func mouseUp(with event: NSEvent) {
            defer {
                dragging = false
                dragOrigin = nil
            }
            guard dragging else { return }
            drop(point(inContent: event))
            drag(nil)
        }

        private func point(inContent event: NSEvent) -> CGPoint {
            guard let content = window?.contentView else { return .zero }
            let location = content.convert(event.locationInWindow, from: nil)
            return CGPoint(x: location.x, y: content.isFlipped ? location.y : content.bounds.height - location.y)
        }
    }
}

struct SessionWindowBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> Background { Background() }
    func updateNSView(_ view: Background, context: Context) {}

    final class Background: NSView {
        private var press: NSEvent?
        private var hold: Task<Void, Never>?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            clearPress()
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            press = event
            hold = Task { [weak self, weak window] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                press = nil
                if window?.isKeyWindow == true { window?.toggleFullScreen(nil) }
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let press else { return }
            let from = press.locationInWindow
            let to = event.locationInWindow
            guard hypot(to.x - from.x, to.y - from.y) >= 3 else { return }
            clearPress()
            window?.performDrag(with: press)
        }

        override func mouseUp(with event: NSEvent) { clearPress() }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { clearPress() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func clearPress() {
            hold?.cancel()
            hold = nil
            press = nil
        }
    }
}
