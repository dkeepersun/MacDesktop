import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import RemoteCore

public struct HostPermissions: Equatable {
    public enum ScreenRecording { case missing, checking, needsRestart, available }

    public let screenRecording: ScreenRecording
    public let accessibility: Bool

    public init(screenRecording: ScreenRecording, accessibility: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }

    public var screenRecordingStatus: PermissionStatus {
        switch screenRecording {
        case .missing: .disabled
        case .checking: .checking
        case .needsRestart: .needsRestart
        case .available: .enabled
        }
    }

    public var screenRecordingAction: PermissionAction? {
        switch screenRecording {
        case .missing: .authorize
        case .needsRestart: .restart
        case .checking, .available: nil
        }
    }

    public var accessibilityStatus: PermissionStatus { accessibility ? .enabled : .disabled }

    public var summaryStatus: PermissionStatus {
        requiresGuidance ? .disabled : screenRecordingStatus
    }

    public var requiresGuidance: Bool {
        unavailablePermissionReason() != nil
    }

    func unavailablePermissionReason() -> DisconnectReason? {
        let screenUnavailable = screenRecording == .missing || screenRecording == .needsRestart
        return switch (screenUnavailable, accessibility) {
        case (true, false): .hostPermissionsMissing
        case (true, true): .hostScreenRecordingMissing
        case (false, false): .hostAccessibilityMissing
        case (false, true): nil
        }
    }
}

@MainActor public protocol HostPermissionAccess {
    var screenRecordingGranted: Bool { get }
    var accessibilityGranted: Bool { get }
    func requestAuthorization(_ permission: PrivacySettings)
    func resetAccessibility() async -> AccessibilityResetResult
    func openSettings(_ url: URL)
}

@MainActor public struct SystemHostPermissionAccess: HostPermissionAccess {
    public init() {}

    public var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }
    public var accessibilityGranted: Bool { AXIsProcessTrusted() }

    public func requestAuthorization(_ permission: PrivacySettings) {
        switch permission {
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
    }

    public func openSettings(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    public func resetAccessibility() async -> AccessibilityResetResult { await AccessibilityReset.run() }
}
