import AppKit
@preconcurrency import ApplicationServices
import RemoteCore
import ScreenCaptureKit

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
    private var checkNextGrant = false
    public private(set) var requestedScreenRecording = false
    private let screenGranted: () -> Bool
    private let accessibilityGranted: () -> Bool
    private let checkCaptureAccess: @MainActor () async throws -> Void
    private let requestAuthorization: @MainActor (PrivacySettings) -> Void
    private let openSettings: @MainActor (URL) -> Void

    public init(
        screenGranted: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
        accessibilityGranted: @escaping () -> Bool = AXIsProcessTrusted,
        checkCaptureAccess: @escaping @MainActor () async throws -> Void = {
            _ = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        },
        requestAuthorization: @escaping @MainActor (PrivacySettings) -> Void = HostPermissionAccess.requestAuthorization,
        openSettings: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.screenGranted = screenGranted
        self.accessibilityGranted = accessibilityGranted
        self.checkCaptureAccess = checkCaptureAccess
        self.requestAuthorization = requestAuthorization
        self.openSettings = openSettings
    }

    public var current: HostPermissions {
        let screen: HostPermissions.ScreenRecording
        if screenGranted() {
            screen = needsRestart ? .needsRestart : .available
        } else {
            needsRestart = false
            checkNextGrant = true
            screen = .missing
        }
        return HostPermissions(screenRecording: screen, accessibility: accessibilityGranted())
    }

    public func checkNewScreenGrant() async {
        guard checkNextGrant, screenGranted() else { return }
        checkNextGrant = false
        do {
            try await checkCaptureAccess()
        } catch let error as SCStreamError where error.code == .userDeclined {
            captureWasDenied()
        } catch {
            // Only a privacy denial establishes that this process cannot use the grant.
        }
    }

    func captureWasDenied() { needsRestart = true }

    public func request(_ permission: PrivacySettings) {
        if permission == .screenRecording { requestedScreenRecording = true }
        requestAuthorization(permission)
        openSettings(permission.url)
    }

    public static func requestAuthorization(_ permission: PrivacySettings) {
        switch permission {
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
    }
}
