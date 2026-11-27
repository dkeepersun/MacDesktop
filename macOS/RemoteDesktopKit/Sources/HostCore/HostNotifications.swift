import AppKit
import UserNotifications

public enum HostNotificationAuthorization: Equatable, Sendable {
    case notDetermined, denied, authorized
}

@MainActor public protocol HostNotificationAccess {
    func authorizationStatus() async -> HostNotificationAuthorization
    func requestAuthorization() async
    func openSettings()
    func post(body: String) async
}

@MainActor public final class SystemHostNotifications: NSObject, HostNotificationAccess, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()

    public override init() {
        super.init()
        center.delegate = self
    }

    public func authorizationStatus() async -> HostNotificationAuthorization {
        let settings = await center.notificationSettings()
        return switch settings.authorizationStatus {
        case .notDetermined: .notDetermined
        case .authorized, .provisional, .ephemeral: .authorized
        case .denied: .denied
        @unknown default: .denied
        }
    }

    public func requestAuthorization() async {
        _ = try? await center.requestAuthorization(options: [.alert])
    }

    public func openSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        NSWorkspace.shared.open(url)
    }

    public func post(body: String) async {
        let content = UNMutableNotificationContent()
        content.title = "主机"
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await center.add(request)
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
