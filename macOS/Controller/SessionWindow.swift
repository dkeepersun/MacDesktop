import AppKit
import ControllerCore
import RemoteCore
import SwiftUI

@MainActor @Observable
final class SessionPresentation {
    let preferences: ControllerPreferences
    var zoom: SessionZoom
    var showsStatistics = false
    /// 「显示全部」 in the statistics overlay; it starts with the summary (DKS-545).
    var showsAllStatistics = false
    var showsKeyboardPermissions = false
    var fullScreenTopInset: CGFloat?
    /// Whether the control bar shows; the session view reports the pointer to it (DKS-545).
    var controlBar = SessionControlBar()
    /// Runs a「会话」menu command for the control bar, as the menu and its shortcut do. The window sets it.
    @ObservationIgnored var perform: (SessionLocalShortcut) -> Void = { _ in }

    init(defaults: UserDefaults = .standard, preferences: ControllerPreferences? = nil) {
        let preferences = preferences ?? ControllerPreferences(defaults: defaults)
        self.preferences = preferences
        zoom = preferences.defaultZoom
    }

    var isFullScreen: Bool { fullScreenTopInset != nil }
    var effectiveZoom: SessionZoom { isFullScreen ? .fit : zoom }

    func resetForNextSession() {
        showsStatistics = false
        showsAllStatistics = false
        showsKeyboardPermissions = false
        controlBar.hide()
        zoom = preferences.defaultZoom
    }
}

enum SessionFullScreenOptions {
    /// macOS only hides the menu bar together with the Dock.
    static func presentation(hidesDock: Bool, hidesMenuBar: Bool) -> NSApplication.PresentationOptions {
        if hidesMenuBar { return [.hideDock, .hideMenuBar] }
        return hidesDock ? [.hideDock, .autoHideMenuBar] : [.autoHideDock, .autoHideMenuBar]
    }
}

/// A standard window: red ends the session, yellow minimizes, green enters full screen.
@MainActor
class SessionWindow: NSWindow, NSWindowDelegate {
    let presentation: SessionPresentation
    var onKeyChanged: (Bool) -> Void = { _ in }
    /// The red button, ⌘W or 文件 › 关闭: the controller shows its host list before the session ends.
    var onUserClose: () -> Void = {}
    private let controller: ControllerSessionEngine
    private var preferences: ControllerPreferences { presentation.preferences }
    private var transitioningFullScreen = false
    private var currentSpaceRestore: (frame: CGRect, options: NSApplication.PresentationOptions,
                                      autosaveName: NSWindow.FrameAutosaveName)?
    /// Full screen that covers the screen in the current Space instead of a new one.
    var fillsCurrentSpace: Bool { currentSpaceRestore != nil }

    init(contentRect: CGRect, controller: ControllerSessionEngine, defaults: UserDefaults = .standard,
         preferences: ControllerPreferences? = nil) {
        self.controller = controller
        presentation = SessionPresentation(defaults: defaults, preferences: preferences)
        super.init(contentRect: contentRect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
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
        presentation.perform = { [weak self] in self?.perform($0) }
        updateTitle()
    }

    /// The host's name, also before the session started and after it ended (DKS-545), followed by「· 网络不稳定」
    /// while ICE is in its grace period (DKS-252).
    private func updateTitle() {
        withObservationTracking {
            let name = controller.sessionWindowHostName ?? "会话"
            title = controller.isNetworkUnstable ? "\(name) · 网络不稳定" : name
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.updateTitle() }
        }
    }

    func installContent<Content: View>(_ content: Content) {
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        contentView = hosting
    }

    /// Restores the saved frame when the settings remember it; otherwise starts centered at the default size.
    func applyFramePreference(autosaveName: NSWindow.FrameAutosaveName) {
        center()
        if preferences.remembersSessionWindowFrame {
            setFrameAutosaveName(autosaveName)
        } else {
            NSWindow.removeFrame(usingName: autosaveName)
        }
    }

    override func toggleFullScreen(_ sender: Any?) {
        if fillsCurrentSpace {
            leaveCurrentSpaceFullScreen()
            return
        }
        guard !transitioningFullScreen, screen != nil else { return }
        if preferences.fullScreenMode == .currentSpace, !styleMask.contains(.fullScreen) {
            enterCurrentSpaceFullScreen()
            return
        }
        super.toggleFullScreen(sender)
    }

    private var fullScreenPresentationOptions: NSApplication.PresentationOptions {
        SessionFullScreenOptions.presentation(hidesDock: preferences.fullScreenHidesDock,
                                              hidesMenuBar: preferences.fullScreenHidesMenuBar)
    }

    private func nativeFullScreenPresentationOptions(replacing options: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        options.subtracting([.hideDock, .hideMenuBar, .autoHideDock, .autoHideMenuBar, .autoHideToolbar])
            .union(.fullScreen).union(fullScreenPresentationOptions)
    }

    private func fullScreenTopInset(on screen: NSScreen?) -> CGFloat {
        let notch = screen?.safeAreaInsets.top ?? 0
        // An auto-hidden menu bar slides over the top of the picture.
        return preferences.fullScreenHidesMenuBar ? notch : max(28, notch)
    }

    private func enterCurrentSpaceFullScreen() {
        guard let screen else { return }
        currentSpaceRestore = (frame, NSApp.presentationOptions, frameAutosaveName)
        // Keep the remembered frame from before filling, even if the app quits or crashes while filled.
        setFrameAutosaveName("")
        presentation.showsKeyboardPermissions = false
        presentation.showsStatistics = false
        presentation.controlBar.hide()
        presentation.fullScreenTopInset = fullScreenTopInset(on: screen)
        if isKeyWindow { NSApp.presentationOptions = fullScreenPresentationOptions }
        showsTitleBar(false)
        setFrame(screen.frame, display: true)
        reportFullScreenPicture()
    }

    /// Filling the current Space shows only the picture; ⌃⌘F and the「会话」menu bring the title bar back.
    private func showsTitleBar(_ shown: Bool) {
        if shown { styleMask.remove(.fullSizeContentView) } else { styleMask.insert(.fullSizeContentView) }
        titleVisibility = shown ? .visible : .hidden
        titlebarAppearsTransparent = !shown
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = !shown
        }
    }

    /// Tells the session the area the picture fills in full screen, so the host can match its shape (DKS-269).
    private func reportFullScreenPicture() {
        guard let inset = presentation.fullScreenTopInset, let screen else {
            controller.setFullScreenPicture(nil)
            return
        }
        controller.setFullScreenPicture(ControllerScreen(
            width: frame.width, height: frame.height - inset, scale: screen.backingScaleFactor
        ))
    }

    private func leaveCurrentSpaceFullScreen() {
        guard let restore = currentSpaceRestore else { return }
        currentSpaceRestore = nil
        NSApp.presentationOptions = restore.options
        presentation.fullScreenTopInset = nil
        presentation.controlBar.hide()
        showsTitleBar(true)
        setFrame(restore.frame, display: true)
        if !restore.autosaveName.isEmpty { setFrameAutosaveName(restore.autosaveName) }
        reportFullScreenPicture()
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        fillsCurrentSpace ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    override func close() {
        leaveCurrentSpaceFullScreen()
        super.close()
    }

    // AppKit leaves a native Space on Esc. In a session Esc belongs to the
    // host, so only the green button, ⌃⌘F and the menu leave full screen.
    override func cancelOperation(_ sender: Any?) {
        if !styleMask.contains(.fullScreen), !fillsCurrentSpace { super.cancelOperation(sender) }
    }

    /// Runs a「会话」menu command. Returns false when it does not apply now, so the key goes on as usual.
    @discardableResult func perform(_ shortcut: SessionLocalShortcut) -> Bool {
        guard shortcut == .fullScreen || controller.state.active else { return false }
        switch shortcut {
        case .fullScreen: toggleFullScreen(nil)
        case .disconnect: Task { await controller.disconnect() }
        case .statistics: presentation.showsStatistics.toggle()
        case .clipboardSync: controller.setClipboardSyncEnabled(!controller.clipboardSyncEnabled)
        case .originalSize:
            // Full screen always fits the picture to the screen.
            guard !presentation.isFullScreen else { return false }
            presentation.zoom = presentation.zoom == .original ? .fit : .original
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

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onUserClose()
        return true
    }

    /// Closing the window ends the session for good, like「断开」: the host hears it and nothing reconnects.
    func windowWillClose(_ notification: Notification) {
        controller.sessionWindowClosed()
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        nativeFullScreenPresentationOptions(replacing: proposed)
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        transitioningFullScreen = true
        presentation.showsKeyboardPermissions = false
        presentation.showsStatistics = false
        presentation.controlBar.hide()
        presentation.fullScreenTopInset = fullScreenTopInset(on: screen)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        transitioningFullScreen = false
        reportFullScreenPicture()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        transitioningFullScreen = false
        presentation.fullScreenTopInset = nil
        reportFullScreenPicture()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = true
        presentation.controlBar.hide()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        transitioningFullScreen = false
        presentation.fullScreenTopInset = nil
        reportFullScreenPicture()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        transitioningFullScreen = false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshFullScreenPresentation()
        onKeyChanged(true)
    }

    private func refreshFullScreenPresentation() {
        guard !transitioningFullScreen, fillsCurrentSpace || styleMask.contains(.fullScreen) else { return }
        // AppKit asks for native presentation options on entry. Settings can change while another window is key.
        let currentOptions = NSApp.presentationOptions
        let options = fillsCurrentSpace ? fullScreenPresentationOptions
            : nativeFullScreenPresentationOptions(replacing: currentOptions)
        if options != currentOptions { NSApp.presentationOptions = options }

        let inset = fullScreenTopInset(on: screen)
        if inset != presentation.fullScreenTopInset {
            presentation.fullScreenTopInset = inset
            reportFullScreenPicture()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let currentSpaceRestore { NSApp.presentationOptions = currentSpaceRestore.options }
        onKeyChanged(false)
    }

    func windowWillMiniaturize(_ notification: Notification) { leaveCurrentSpaceFullScreen() }
    func windowDidMiniaturize(_ notification: Notification) { updatePictureVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updatePictureVisibility() }
    func windowDidChangeOcclusionState(_ notification: Notification) { updatePictureVisibility() }

    private func updatePictureVisibility() {
        controller.setSessionWindowVisible(!isMiniaturized && occlusionState.contains(.visible))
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
