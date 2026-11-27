import Foundation
import Observation
import OSLog
import ServiceManagement

enum HostLoginItemStatus {
    case notRegistered, enabled, requiresApproval, notFound
}

@MainActor protocol HostLoginItemAccess {
    var status: HostLoginItemStatus { get }
    func register() throws
    func unregister() throws
    func openSettings()
}

@MainActor private struct SystemHostLoginItemAccess: HostLoginItemAccess {
    private let service = SMAppService.mainApp

    var status: HostLoginItemStatus {
        switch service.status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }

    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
    func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}

@MainActor @Observable public final class HostLoginItemSettings {
    public struct ApprovalPrompt {
        public let message = "需要在系统设置中允许"
        public let buttonTitle = "打开登录项设置…"
        public let openSettings: @MainActor () -> Void
    }

    private static let initializedKey = "hostLoginItemInitialized"
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "login-item")
    private let access: any HostLoginItemAccess
    private let defaults: UserDefaults
    private var status: HostLoginItemStatus

    public var isEnabled: Bool { status == .enabled }
    public var approvalPrompt: ApprovalPrompt? {
        guard status == .requiresApproval else { return nil }
        return ApprovalPrompt(openSettings: access.openSettings)
    }
    public private(set) var updateFailed = false

    public convenience init() {
        self.init(access: SystemHostLoginItemAccess(), defaults: .standard)
    }

    init(access: any HostLoginItemAccess, defaults: UserDefaults) {
        self.access = access
        self.defaults = defaults
        status = access.status
    }

    public func registerOnFirstLaunch() {
        guard !defaults.bool(forKey: Self.initializedKey) else {
            refresh()
            return
        }
        setEnabled(true)
    }

    public func setEnabled(_ enabled: Bool) {
        refresh()
        guard enabled != isEnabled, status != .requiresApproval else { return }
        var failed = false
        do {
            if enabled {
                try access.register()
            } else {
                try access.unregister()
            }
        } catch {
            logger.error("Cannot update host login item: \(error.localizedDescription)")
            failed = true
        }
        refresh()
        updateFailed = failed && isEnabled != enabled && status != .requiresApproval
    }

    public func refresh() {
        let current = access.status
        if current == .enabled || current == .requiresApproval,
           !defaults.bool(forKey: Self.initializedKey) {
            defaults.set(true, forKey: Self.initializedKey)
        }
        guard status != current else { return }
        status = current
        updateFailed = false
    }
}
