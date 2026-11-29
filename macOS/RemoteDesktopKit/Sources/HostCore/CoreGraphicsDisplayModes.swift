import CoreGraphics

/// Display modes through the public CoreGraphics configuration API, without virtual displays.
@MainActor public final class CoreGraphicsDisplayModes: DisplayModeControl {
    // Without this option CoreGraphics leaves out most HiDPI modes.
    private static let listOptions = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary

    public init() {}

    public func currentMode(of display: CGDirectDisplayID) -> DisplayMode? {
        guard CGDisplayIsOnline(display) != 0, let mode = CGDisplayCopyDisplayMode(display) else { return nil }
        return DisplayMode(mode)
    }

    public func modes(of display: CGDirectDisplayID) -> [DisplayMode] {
        allModes(of: display).filter { $0.isUsableForDesktopGUI() }.map(DisplayMode.init)
    }

    public func setMode(_ mode: DisplayMode, of display: CGDirectDisplayID) -> Bool {
        guard let target = allModes(of: display).first(where: { DisplayMode($0) == mode }) else { return false }
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        guard CGConfigureDisplayWithDisplayMode(configuration, display, target, nil) == .success else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        // App-only: the window server returns the display to the user's own mode when the host quits or crashes,
        // and the mode is never saved as the user's setting, so a restart or logout also restores it.
        return CGCompleteDisplayConfiguration(configuration, .forAppOnly) == .success
    }

    private func allModes(of display: CGDirectDisplayID) -> [CGDisplayMode] {
        CGDisplayCopyAllDisplayModes(display, Self.listOptions) as? [CGDisplayMode] ?? []
    }
}

extension DisplayMode {
    init(_ mode: CGDisplayMode) {
        self.init(id: mode.ioDisplayModeID, width: mode.width, height: mode.height,
                  pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight, refreshRate: mode.refreshRate)
    }
}
