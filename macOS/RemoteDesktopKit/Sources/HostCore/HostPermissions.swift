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

    public var requiresGuidance: Bool {
        unavailablePermissionReason() != nil
    }

    func unavailablePermissionReason(screenCaptureUnavailable: Bool = false) -> DisconnectReason? {
        let screenUnavailable = screenCaptureUnavailable || screenRecording == .missing || screenRecording == .needsRestart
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
}
