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
    /// Where the app was when it last registered the login item. The system's record keeps that path, so a host
    /// that moved, such as from ~/Applications to /Applications, registers again from its new place.
    private static let registeredPathKey = "hostLoginItemBundlePath"
    private static let reregistrationPendingKey = "hostLoginItemReregistrationPending"
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "login-item")
    private let access: any HostLoginItemAccess
    private let defaults: UserDefaults
    private let bundlePath: String
    private var status: HostLoginItemStatus

    public var isEnabled: Bool { status == .enabled }
    private var isRegistered: Bool { isEnabled || status == .requiresApproval }

    public var approvalPrompt: ApprovalPrompt? {
        guard status == .requiresApproval else { return nil }
        return ApprovalPrompt(openSettings: access.openSettings)
    }
    public private(set) var updateFailed = false

    /// What the setup and settings windows show for a failed update (DKS-521): the login item did not register,
    /// or did not turn off, and the button tries the same change again.
    public struct UpdateFailure {
        public let message: String
        public let buttonTitle: String
        public let retry: @MainActor () -> Void
    }

    public var updateFailure: UpdateFailure? {
        guard updateFailed else { return nil }
        let enable = !isEnabled
        return UpdateFailure(
            message: enable ? "未能注册开机自动启动。" : "未能关闭开机自动启动。",
            buttonTitle: enable ? "重新注册开机自动启动" : "重新关闭开机自动启动",
            retry: { [weak self] in self?.setEnabled(enable) }
        )
    }

    public convenience init() {
        self.init(access: SystemHostLoginItemAccess(), defaults: .standard, bundlePath: Bundle.main.bundleURL.path)
    }

    init(access: any HostLoginItemAccess, defaults: UserDefaults, bundlePath: String) {
        self.access = access
        self.defaults = defaults
        self.bundlePath = bundlePath
        status = access.status
    }

    /// Turns the login item on the first time the host has signed in and connected (DKS-510), and again at later
    /// launches until that works. Once it was on, it stays as the user set it.
    public func turnOnAfterFirstSignIn() {
        guard !defaults.bool(forKey: Self.initializedKey) else { return }
        setEnabled(true)
    }

    /// Starts or resumes login item re-registration for a host that moved to an Applications folder.
    public func updateOnLaunch() {
        refresh()
        guard defaults.bool(forKey: Self.initializedKey), isInApplicationsFolder else { return }
        if isEnabled {
            guard let registeredPath = defaults.string(forKey: Self.registeredPathKey),
                  registeredPath != bundlePath else { return }
            // Save the intent before removing the old item so the next launch can resume an interrupted move.
            defaults.set(true, forKey: Self.reregistrationPendingKey)
            do {
                try access.unregister()
            } catch {
                logger.error("Cannot unregister the moved host login item: \(error.localizedDescription)")
                defaults.removeObject(forKey: Self.reregistrationPendingKey)
                refresh()
                return
            }
        } else {
            guard defaults.bool(forKey: Self.reregistrationPendingKey) else { return }
            if status == .requiresApproval {
                defaults.removeObject(forKey: Self.reregistrationPendingKey)
                return
            }
        }
        logger.info("Registering the host login item again from \(self.bundlePath, privacy: .public)")
        var registered = true
        do {
            try access.register()
        } catch {
            logger.error("Cannot register the moved host login item: \(error.localizedDescription)")
            registered = false
        }
        refresh()
        recordRegistration(succeeded: registered)
        updateFailed = !isRegistered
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
        if enabled {
            recordRegistration(succeeded: !failed)
        } else if !isEnabled {
            defaults.removeObject(forKey: Self.reregistrationPendingKey)
        }
        updateFailed = failed && isEnabled != enabled && status != .requiresApproval
    }

    /// A copy opened from the DMG, a translocated download or a debug build must not take the login item away from
    /// the installed host.
    private var isInApplicationsFolder: Bool {
        let folder = URL(fileURLWithPath: bundlePath).deletingLastPathComponent().standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").path
        return folder == "/Applications" || folder == home
    }

    private func recordRegistration(succeeded: Bool) {
        if isRegistered { defaults.removeObject(forKey: Self.reregistrationPendingKey) }
        if succeeded || isRegistered { defaults.set(bundlePath, forKey: Self.registeredPathKey) }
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
