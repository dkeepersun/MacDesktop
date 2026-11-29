import AppKit

public enum AppAboutPanel {
    @MainActor
    public static func show() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        if let revision = Bundle.main.object(forInfoDictionaryKey: "MacDesktopSourceRevision") as? String,
           !revision.isEmpty {
            options[.credits] = NSAttributedString(string: "Git \(revision)")
        }
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: options)
    }
}
