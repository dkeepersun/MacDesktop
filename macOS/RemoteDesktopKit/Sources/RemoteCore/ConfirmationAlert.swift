import AppKit

/// The alert both apps ask with before an action that ends something: signing out, removing a shared host, replacing
/// the share code, disconnecting the session, installing an update that ends it (DKS-548 H1, from DKS-585).
///
/// 「取消」 is the default button, so Return does not act, and Esc cancels too; the action is red and has no key.
/// `NSAlert` would decide the keys from the titles: it gives Esc instead of Return to a button titled like AppKit's
/// localized 「Cancel」, which 「取消」 is in the Chinese apps, and then no button is the default. So the keys are set
/// here. The tests pass AppKit's localized 「Cancel」 as `cancelTitle` too, since AppKit runs in English there.
public enum ConfirmationAlert {
    /// The alert, laid out: `buttons` is 「取消」 then the action, which `confirm(_:)` reads as the second button.
    /// `accessory` goes under the text, such as the uninstall alert's buttons that open System Settings (DKS-594):
    /// its controls take neither Return nor Esc.
    @MainActor public static func make(
        message: String, information: String, action: String, cancelTitle: String = "取消", accessory: NSView? = nil
    ) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        alert.accessoryView = accessory
        let cancel = alert.addButton(withTitle: cancelTitle)
        cancel.keyEquivalent = "\r"
        let act = alert.addButton(withTitle: action)
        act.keyEquivalent = ""
        act.hasDestructiveAction = true
        // A button has one key: Esc gets a button of no size that clicks 「取消」, added once the alert laid out its
        // own, so the alert keeps its size. VoiceOver must not find it: its cell is the accessibility element the
        // panel lists, so both are hidden.
        alert.layout()
        let escape = NSButton(frame: .zero)
        escape.isBordered = false
        escape.title = ""
        escape.keyEquivalent = "\u{1b}"
        escape.refusesFirstResponder = true
        escape.setAccessibilityElement(false)
        escape.cell?.setAccessibilityElement(false)
        escape.target = cancel
        escape.action = #selector(NSButton.performClick(_:))
        alert.window.contentView?.addSubview(escape)
        return alert
    }

    /// Runs `alert` in front of everything: true when the action was clicked.
    @MainActor public static func confirm(_ alert: NSAlert) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return confirms(alert.runModal())
    }

    /// Whether `runModal()` answering `response` goes ahead (DKS-592): only the action, the second button. 「取消」, which
    /// Return and Esc click, is the first; anything else, like a modal session stopped or aborted, does not act either.
    public static func confirms(_ response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }
}
