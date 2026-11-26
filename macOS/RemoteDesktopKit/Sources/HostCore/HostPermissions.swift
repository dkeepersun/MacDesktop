import AppKit
@preconcurrency import ApplicationServices
import RemoteCore

public struct HostPermissions: Equatable {
    public enum ScreenRecording { case missing, needsRestart, available }

    public let screenRecording: ScreenRecording
    public let accessibility: Bool

    public init(screenRecording: ScreenRecording, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }

    public var requiresGuidance: Bool { missingPermissionReason != nil }

    var missingPermissionReason: DisconnectReason? {
        switch (screenRecording == .available, accessibility) {
        case (false, false): .hostPermissionsMissing
        case (false, true): .hostScreenRecordingMissing
        case (true, false): .hostAccessibilityMissing
        case (true, true): nil
        }
    }
}

@MainActor public final class HostPermissionAccess {
    private var needsRestart = false
    private let screenGranted: () -> Bool
    private let accessibilityGranted: () -> Bool
    public let request: @MainActor (PrivacySettings) -> Void

    public init(screenGranted: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
                accessibilityGranted: @escaping () -> Bool = AXIsProcessTrusted,
                requestAndOpen: @escaping @MainActor (PrivacySettings) -> Void = HostPermissionAccess.requestAndOpen) {
        self.screenGranted = screenGranted
        self.accessibilityGranted = accessibilityGranted
        self.request = requestAndOpen
    }

    public var current: HostPermissions {
        let granted = screenGranted()
        if !granted { needsRestart = true }
        let screen: HostPermissions.ScreenRecording = granted ? (needsRestart ? .needsRestart : .available) : .missing
        return HostPermissions(screenRecording: screen, accessibility: accessibilityGranted())
    }

    func captureWasDenied() { needsRestart = true }

    public static func requestAndOpen(_ permission: PrivacySettings) {
        switch permission {
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
        NSWorkspace.shared.open(permission.url)
    }
}
