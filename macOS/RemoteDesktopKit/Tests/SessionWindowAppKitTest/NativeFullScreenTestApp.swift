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
        try? "The AppKit test process started without completing its event loop.".write(
            to: resultURL, atomically: true, encoding: .utf8
        )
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
    private var enteredFullScreen = false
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
        let window = SessionWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300), controller: controller)
        defer { window.close() }
        window.center()
        window.installContent(Color.black)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        guard let screen = window.screen else {
            throw CheckFailure("The test app has no NSScreen. \(activationDetails(window))")
        }
        guard let greenButton = window.standardWindowButton(.zoomButton), !greenButton.isHiddenOrHasHiddenAncestor,
              greenButton.isEnabled else {
            throw CheckFailure("The green full-screen button is unavailable. \(activationDetails(window))")
        }
        let originalFrame = window.frame
        window.presentation.zoom = .original
        window.presentation.showsStatistics = true

        let center = NotificationCenter.default
        let didEnter = center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window,
                                          queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredFullScreen = true }
        }
        defer { center.removeObserver(didEnter) }
        greenButton.performClick(nil)
        try await waitUntil("The window did not enter the screen-sized native Space with both auto-hide options.", details: {
            "\(activationDetails(window)), entered=\(enteredFullScreen), frame=\(window.frame), " +
                "display=\(screen.frame), options=\(NSApp.presentationOptions.rawValue)"
        }) {
            // The system reports only `.fullScreen` for a native Space; the
            // options the active app applies carry the auto-hide choices.
            enteredFullScreen && window.styleMask.contains(.fullScreen) && window.frame == screen.frame &&
                NSApp.presentationOptions.contains([.fullScreen, .autoHideDock, .autoHideMenuBar])
        }
        guard window.contentView?.bounds.size == screen.frame.size, window.titleVisibility == .hidden,
              window.standardWindowButton(.closeButton)?.isHidden != false, !window.presentation.showsStatistics,
              window.presentation.effectiveZoom == .fit else {
            throw CheckFailure("Full-screen content, chrome, or viewport state did not match the display.")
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
        guard window.styleMask.contains(.fullScreen), window.frame == screen.frame else {
            throw CheckFailure("Esc left the native Space. frame=\(window.frame)")
        }
        guard let exitButton = window.standardWindowButton(.zoomButton), exitButton.isEnabled else {
            throw CheckFailure("The native full-screen exit button is unavailable.")
        }
        exitButton.performClick(nil)
        try await waitUntil("Leaving the native Space did not restore the window and zoom.") {
            !window.styleMask.contains(.fullScreen) && window.frame == originalFrame &&
                window.presentation.effectiveZoom == .original
        }
        return screen.frame.size
    }

    private func waitUntil(_ message: String, details: () -> String = { "" }, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard .now < deadline else { throw CheckFailure("\(message) \(details())") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor private func activationDetails(_ window: NSWindow? = nil) -> String {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    let onConsole = (session?["kCGSSessionOnConsoleKey"] as? Bool).map { String($0) } ?? "unavailable"
    let loginDone = (session?["kCGSessionLoginDoneKey"] as? Bool).map { String($0) } ?? "unavailable"
    let key = window.map { String($0.isKeyWindow) } ?? "unavailable"
    return "active=\(NSApp.isActive), key=\(key), policy=\(NSApp.activationPolicy().rawValue), " +
        "onConsole=\(onConsole), loginDone=\(loginDone)"
}

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
