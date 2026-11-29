import AppKit
import ControllerCore
import SwiftUI

@main @MainActor
struct NativeFullScreenTestApp {
    static func main() {
        let arguments = CommandLine.arguments
        guard let resultIndex = arguments.firstIndex(of: "--test-result"),
              let resultPath = arguments.dropFirst(resultIndex + 1).first else { exit(1) }
        let resultURL = URL(fileURLWithPath: resultPath)
        let application = NSApplication.shared
        let check = NativeFullScreenCheck(resultURL: resultURL)
        application.delegate = check
        try? "The AppKit test process did not finish launching. \(activationDetails())".write(
            to: resultURL, atomically: true, encoding: .utf8
        )
        application.run()
        if !check.passed { exit(1) }
    }
}

@MainActor
private final class NativeFullScreenCheck: NSObject, NSApplicationDelegate {
    private(set) var passed = false
    private var timeline = ""
    private let resultURL: URL

    init(resultURL: URL) { self.resultURL = resultURL }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateCancel }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                let size = try await checkWindow()
                let result = """
                SessionWindowAppKitTest: native Space covers \(size), with menu and Dock auto-hide.
                SessionWindowAppKitTest: native Space entry and exit verified.
                SessionWindowAppKitTest: green, yellow and red buttons verified; red closed the window inside the native Space.
                SessionWindowAppKitTest: \(timeline)
                """
                try result.write(to: resultURL, atomically: true, encoding: .utf8)
                passed = true
            } catch {
                try? "SessionWindowAppKitTest: \(error)".write(to: resultURL, atomically: true, encoding: .utf8)
            }
            NSApp.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                             timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(wake, atStart: false)
            }
        }
    }

    private func checkWindow() async throws -> CGSize {
        let controller = ControllerSessionEngine(name: "控制端", installationID: "appkit-test", makePeer: { _, _ in
            throw CheckFailure("The window test does not start a peer.")
        })
        let suite = "SessionWindowAppKitTest.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw CheckFailure("No test defaults.") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ControllerPreferences(defaults: defaults)
        let window = ObservedSessionWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300),
                                           controller: controller, defaults: defaults, preferences: preferences)
        defer { window.close() }
        let events = WindowEvents(window: window)
        defer { events.stop() }
        window.center()
        window.installContent(Color.black)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        guard let screen = window.screen else {
            throw CheckFailure("The test app has no NSScreen. \(activationDetails(window))")
        }
        let buttons = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map { type in
            guard let button = window.standardWindowButton(type), !button.isHiddenOrHasHiddenAncestor,
                  button.isEnabled else {
                throw CheckFailure("The standard \(type) button is unavailable. \(activationDetails(window))")
            }
            return button
        }
        let (redButton, yellowButton, greenButton) = (buttons[0], buttons[1], buttons[2])
        guard window.titleVisibility == .visible, !window.styleMask.contains(.fullSizeContentView) else {
            throw CheckFailure("The session window has no standard title bar. \(activationDetails(window))")
        }
        let originalFrame = window.frame
        window.presentation.zoom = .original
        window.presentation.showsStatistics = true
        func details() -> String {
            "\(activationDetails(window)), visible=\(window.occlusionState.contains(.visible)), " +
                "fullScreen=\(window.styleMask.contains(.fullScreen)), frame=\(window.frame), " +
                "display=\(screen.frame), options=\(NSApp.presentationOptions.rawValue), \(events.summary)"
        }
        func stage(started: String) -> String {
            events.saw(started) ? "AppKit started the transition but did not finish it."
                : "AppKit did not start a transition after the green button click."
        }

        // Activation and ordering front finish asynchronously; a person only
        // clicks the green button on a window that is already on screen.
        try await events.wait("The test window did not become the visible key window of the active app.",
                              details: details) {
            NSApp.isActive && window.isKeyWindow && window.occlusionState.contains(.visible)
        }
        events.record("click")
        greenButton.performClick(nil)
        try await events.wait("The window did not finish entering the native Space.", details: {
            "\(stage(started: "willEnter")) \(details())"
        }) { events.saw("didEnter") || events.saw("didFailToEnter") }
        guard !events.saw("didFailToEnter") else {
            throw CheckFailure("AppKit failed to enter the native Space. \(details())")
        }
        // The system reports only `.fullScreen` for a native Space; the
        // options the active app applies carry the auto-hide choices.
        guard window.styleMask.contains(.fullScreen), window.frame == screen.frame,
              NSApp.presentationOptions.contains([.fullScreen, .autoHideDock, .autoHideMenuBar]) else {
            throw CheckFailure("The native Space does not cover the display with both auto-hide options. \(details())")
        }
        // AppKit slides the title bar in over the picture only while the pointer is at the top.
        guard window.contentView?.bounds.size == screen.frame.size, !window.presentation.showsStatistics,
              window.presentation.effectiveZoom == .fit else {
            throw CheckFailure("Full-screen content or viewport state did not match the display. \(details())")
        }
        // Esc belongs to the host, so the native Space must stay put.
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let escape = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                                charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
                                                keyCode: 53) else { throw CheckFailure("Could not create Esc.") }
            window.sendEvent(escape)
        }
        try await Task.sleep(for: .seconds(1))
        guard window.styleMask.contains(.fullScreen), window.frame == screen.frame, !events.saw("willExit") else {
            throw CheckFailure("Esc left the native Space. \(details())")
        }
        guard let exitButton = window.standardWindowButton(.zoomButton), exitButton.isEnabled else {
            throw CheckFailure("The native full-screen exit button is unavailable. \(details())")
        }
        events.record("exitClick")
        exitButton.performClick(nil)
        try await events.wait("The window did not finish leaving the native Space.", details: {
            "\(stage(started: "willExit")) \(details())"
        }) { events.saw("didExit") || events.saw("didFailToExit") }
        guard !events.saw("didFailToExit") else {
            throw CheckFailure("AppKit failed to leave the native Space. \(details())")
        }
        // On a loaded machine an exit that Esc started can begin after the 1 s check.
        guard !events.saw("willExit", before: "exitClick") else {
            throw CheckFailure("Esc started leaving the native Space. \(details())")
        }
        guard !window.styleMask.contains(.fullScreen), window.frame == originalFrame,
              window.presentation.effectiveZoom == .original else {
            throw CheckFailure("Leaving the native Space did not restore the window and zoom. " +
                               "original=\(originalFrame), zoom=\(window.presentation.effectiveZoom), \(details())")
        }

        // The yellow button minimizes to the Dock; restoring brings the same frame back.
        events.record("minimizeClick")
        yellowButton.performClick(nil)
        try await events.wait("The window did not minimize.", details: details) { events.saw("didMiniaturize") }
        guard window.isMiniaturized else { throw CheckFailure("The yellow button did not minimize. \(details())") }
        window.deminiaturize(nil)
        try await events.wait("The window did not come back from the Dock.", details: details) {
            events.saw("didDeminiaturize")
        }
        guard !window.isMiniaturized, window.frame == originalFrame else {
            throw CheckFailure("Restoring from the Dock did not bring the window back. \(details())")
        }

        // With「在当前空间铺满」the green button fills the screen in this Space and hides the title bar.
        preferences.fullScreenMode = .currentSpace
        greenButton.performClick(nil)
        guard window.fillsCurrentSpace, !window.styleMask.contains(.fullScreen), window.frame == screen.frame,
              window.contentView?.frame.size == screen.frame.size, greenButton.isHidden else {
            throw CheckFailure("The green button did not fill the current Space. \(details())")
        }
        window.perform(.fullScreen)
        guard !window.fillsCurrentSpace, window.frame == originalFrame, !greenButton.isHiddenOrHasHiddenAncestor else {
            throw CheckFailure("Leaving the filled Space did not restore the window. \(details())")
        }

        // In a native Space the title bar slides in at the top, and its red button
        // closes the window and hands the controller back its host list.
        preferences.fullScreenMode = .separateSpace
        events.record("enterBeforeClose")
        greenButton.performClick(nil)
        try await events.wait("The window did not enter the native Space again.", details: details) {
            events.saw("didEnter", after: "enterBeforeClose") || events.saw("didFailToEnter")
        }
        guard window.styleMask.contains(.fullScreen) else {
            throw CheckFailure("AppKit failed to enter the native Space again. \(details())")
        }
        var returnedToHostList = false
        window.onUserClose = { returnedToHostList = true }
        events.record("closeClick")
        redButton.performClick(nil)
        try await events.wait("The red button did not close the full-screen window.", details: details) {
            events.saw("willClose")
        }
        guard returnedToHostList, !window.isVisible else {
            throw CheckFailure("The red button did not close the session window. \(details())")
        }
        timeline = events.summary
        return screen.frame.size
    }
}

/// Only keeps a lost AppKit event from hanging the test app: every wait ends on
/// the event itself. On a loaded machine each step can take seconds (DKS-494);
/// the three waits and the Esc check stay inside the caller's wait for the app.
private let nativeSpaceHangLimit: Duration = .seconds(15)

/// Notes each activation, window and full-screen event with its time, so a
/// failure shows whether AppKit never started, never finished or refused a transition.
@MainActor
private final class WindowEvents {
    private let start = ContinuousClock.now
    private var timeline: [(label: String, at: Duration)] = []
    private var observers: [NSObjectProtocol] = []
    private var wake: CheckedContinuation<Void, Never>?

    init(window: ObservedSessionWindow) {
        let watched: [(Notification.Name, String, AnyObject)] = [
            (NSApplication.didBecomeActiveNotification, "active", NSApp),
            (NSWindow.didBecomeKeyNotification, "key", window),
            (NSWindow.didChangeOcclusionStateNotification, "occlusion", window),
            (NSWindow.willEnterFullScreenNotification, "willEnter", window),
            (NSWindow.didEnterFullScreenNotification, "didEnter", window),
            (NSWindow.willExitFullScreenNotification, "willExit", window),
            (NSWindow.didExitFullScreenNotification, "didExit", window),
            (NSWindow.didMiniaturizeNotification, "didMiniaturize", window),
            (NSWindow.didDeminiaturizeNotification, "didDeminiaturize", window),
            (NSWindow.willCloseNotification, "willClose", window),
        ]
        for (name, label, object) in watched {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) {
                [weak self] _ in MainActor.assumeIsolated { self?.record(label) }
            })
        }
        window.onFullScreenFailure = { [weak self] in self?.record($0) }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    func record(_ label: String) {
        timeline.append((label, .now - start))
        resume()
    }

    func saw(_ label: String) -> Bool { timeline.contains { $0.label == label } }

    func saw(_ label: String, after earlier: String) -> Bool {
        guard let start = timeline.firstIndex(where: { $0.label == earlier }) else { return false }
        return timeline[start...].contains { $0.label == label }
    }

    func saw(_ label: String, before later: String) -> Bool {
        guard let index = timeline.firstIndex(where: { $0.label == label }) else { return false }
        return timeline.firstIndex { $0.label == later }.map { index < $0 } ?? true
    }

    var summary: String {
        let entries = timeline.map { "\($0.label)@\(Int($0.at / .milliseconds(1)))ms" }
        return "events=[\(entries.joined(separator: ", "))]"
    }

    /// Re-checks `condition` after each recorded event. The waiting task resumes
    /// only after the notification's poster returns, so the window delegate has run.
    func wait(_ message: String, details: () -> String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + nativeSpaceHangLimit
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(until: deadline)) != nil else { return }
            self?.resume()
        }
        defer { timer.cancel() }
        while !condition() {
            guard .now < deadline else {
                throw CheckFailure("\(message) Waited \(nativeSpaceHangLimit). \(details())")
            }
            await withCheckedContinuation { wake = $0 }
        }
    }

    private func resume() {
        wake?.resume()
        wake = nil
    }
}

/// Reports AppKit's refusals, which arrive only as delegate callbacks.
private final class ObservedSessionWindow: SessionWindow {
    var onFullScreenFailure: (String) -> Void = { _ in }

    override func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        super.windowDidFailToEnterFullScreen(window)
        onFullScreenFailure("didFailToEnter")
    }

    override func windowDidFailToExitFullScreen(_ window: NSWindow) {
        super.windowDidFailToExitFullScreen(window)
        onFullScreenFailure("didFailToExit")
    }
}

@MainActor private func activationDetails(_ window: NSWindow? = nil) -> String {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    let onConsole = (session?["kCGSSessionOnConsoleKey"] as? Bool).map { String($0) } ?? "unavailable"
    let loginDone = (session?["kCGSessionLoginDoneKey"] as? Bool).map { String($0) } ?? "unavailable"
    let locked = (session?["CGSSessionScreenIsLocked"] as? Bool).map { String($0) } ?? "false"
    let key = window.map { String($0.isKeyWindow) } ?? "unavailable"
    return "active=\(NSApp.isActive), key=\(key), policy=\(NSApp.activationPolicy().rawValue), " +
        "onConsole=\(onConsole), loginDone=\(loginDone), locked=\(locked)"
}

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
