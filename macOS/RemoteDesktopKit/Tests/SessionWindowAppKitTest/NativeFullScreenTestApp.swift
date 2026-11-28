import AppKit
import ControllerCore
import SwiftUI

@main @MainActor
struct NativeFullScreenTestApp {
    static func main() {
        let application = NSApplication.shared
        let check = NativeFullScreenCheck()
        application.delegate = check
        guard application.setActivationPolicy(.regular) else {
            print("AppKit test could not activate as a regular app.")
            exit(1)
        }
        application.run()
        if !check.passed { exit(1) }
    }
}

@MainActor
private final class NativeFullScreenCheck: NSObject, NSApplicationDelegate {
    private(set) var passed = false
    private var enteredFullScreen = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateCancel }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                try await checkWindow()
                passed = true
                print("SessionWindowAppKitTest: native Space entry and exit verified.")
            } catch {
                print("SessionWindowAppKitTest: \(error)")
            }
            NSApp.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                             timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(wake, atStart: false)
            }
        }
    }

    private func checkWindow() async throws {
        let controller = ControllerSessionEngine(name: "控制端", installationID: "appkit-test", makePeer: { _, _ in
            throw CheckFailure("The window test does not start a peer.")
        })
        let window = SessionWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 300), controller: controller)
        defer { window.close() }
        window.center()
        window.installContent(Color.black)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try await waitUntil("The session window could not become key.") { NSApp.isActive && window.isKeyWindow }
        guard let screen = window.screen else { throw CheckFailure("The test app has no NSScreen.") }
        let originalFrame = window.frame
        window.presentation.zoom = .original
        window.presentation.showsStatistics = true

        let center = NotificationCenter.default
        let didEnter = center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window,
                                          queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredFullScreen = true }
        }
        defer { center.removeObserver(didEnter) }
        try toggleFullScreen(window)
        try await waitUntil("The window did not enter the screen-sized native Space with both auto-hide options.") {
            enteredFullScreen && window.styleMask.contains(.fullScreen) && window.frame == screen.frame &&
                NSApp.currentSystemPresentationOptions.contains([.autoHideDock, .autoHideMenuBar])
        }
        guard window.contentView?.bounds.size == screen.frame.size, window.titleVisibility == .hidden,
              window.standardWindowButton(.closeButton)?.isHidden != false, !window.presentation.showsStatistics,
              window.presentation.effectiveZoom == .fit else {
            throw CheckFailure("Full-screen content, chrome, or viewport state did not match the display.")
        }
        print("SessionWindowAppKitTest: native Space covers \(screen.frame.size), with menu and Dock auto-hide.")

        try toggleFullScreen(window)
        try await waitUntil("Leaving the native Space did not restore the window and zoom.") {
            !window.styleMask.contains(.fullScreen) && window.frame == originalFrame &&
                window.presentation.effectiveZoom == .original
        }
    }

    private func toggleFullScreen(_ window: SessionWindow) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .command],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: "f",
                                            charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 0x03) else {
            throw CheckFailure("AppKit could not create the full-screen shortcut event.")
        }
        window.sendEvent(event)
    }

    private func waitUntil(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard .now < deadline else { throw CheckFailure(message) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
