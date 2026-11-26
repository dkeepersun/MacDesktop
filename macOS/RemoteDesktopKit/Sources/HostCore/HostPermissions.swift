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
        !accessibility || screenRecording == .missing || screenRecording == .needsRestart
    }

    var unavailablePermissionReason: DisconnectReason? {
        switch (screenRecording, accessibility) {
        case (.missing, false), (.needsRestart, false): .hostPermissionsMissing
        case (.missing, true), (.needsRestart, true): .hostScreenRecordingMissing
        case (.available, false), (.checking, false): .hostAccessibilityMissing
        case (.available, true), (.checking, true): nil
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
