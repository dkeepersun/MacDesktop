import AppKit
@preconcurrency import ApplicationServices

@MainActor public protocol ControllerPermissionAccess {
    var accessibilityGranted: Bool { get }
    func requestAuthorization()
    func openSettings(_ url: URL)
}

@MainActor public struct SystemControllerPermissionAccess: ControllerPermissionAccess {
    public init() {}

    public var accessibilityGranted: Bool { AXIsProcessTrusted() }

    public func requestAuthorization() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    public func openSettings(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
