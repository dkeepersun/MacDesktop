import Foundation
@testable import HostCore
import Testing

private let installed = "/Applications/MacDesktop Host.app"
private let renamedFrom = "/Applications/Host.app"

/// DKS-510: a host that has not signed in does not turn launch at login on.
@Test @MainActor func hostRegistersLoginItemOnlyAtTheFirstSignIn() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()

    let signedOut = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    signedOut.updateOnLaunch()
    #expect(!signedOut.isEnabled)
    #expect(access.actions.isEmpty)

    let firstLaunch = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    firstLaunch.launchSignedIn()
    #expect(firstLaunch.isEnabled)
    #expect(access.actions == [.register])

    access.status = .notRegistered
    let nextLaunch = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    nextLaunch.launchSignedIn()
    #expect(!nextLaunch.isEnabled)
    #expect(access.actions == [.register])
}

@Test @MainActor func hostRetriesFailedLoginItemRegistrationOnNextLaunch() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    access.statusAfterRegister = .notRegistered
    access.registrationFails = true

    let firstLaunch = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    firstLaunch.launchSignedIn()
    #expect(access.actions == [.register])
    #expect(!firstLaunch.isEnabled)

    access.statusAfterRegister = .enabled
    access.registrationFails = false
    let nextLaunch = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    nextLaunch.launchSignedIn()
    #expect(nextLaunch.isEnabled)
    #expect(access.actions == [.register, .register])
}

@Test @MainActor func hostLeavesLoginItemAloneWhileItsLocationIsUnchanged() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()

    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed).launchSignedIn()
    let nextLaunch = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    nextLaunch.launchSignedIn()

    #expect(nextLaunch.isEnabled)
    #expect(access.actions == [.register])
}

/// DKS-506: the system's login item record keeps the app's path, so after Host.app is replaced by
/// MacDesktop Host.app it would still point at the deleted copy.
@Test @MainActor func hostReregistersLoginItemAfterTheAppMoves() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: renamedFrom).launchSignedIn()

    let moved = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    moved.launchSignedIn()
    #expect(moved.isEnabled)
    #expect(!moved.updateFailed)
    #expect(access.actions == [.register, .unregister, .register])

    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed).launchSignedIn()
    #expect(access.actions == [.register, .unregister, .register])
}

/// macOS may ask for approval again after the new registration; that registration still counts.
@Test @MainActor func hostDoesNotReregisterALoginItemWaitingForApproval() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: renamedFrom).launchSignedIn()
    access.statusAfterRegister = .requiresApproval

    let moved = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    moved.launchSignedIn()
    #expect(moved.approvalPrompt != nil)
    #expect(!moved.updateFailed)
    #expect(access.actions == [.register, .unregister, .register])

    // The user allows it in System Settings.
    access.status = .enabled
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed).launchSignedIn()
    #expect(access.actions == [.register, .unregister, .register])
}

/// A copy opened from the DMG, a translocated download or a debug build would take the login item away from the
/// installed host.
@Test(arguments: [
    "/Volumes/MacDesktop Host/MacDesktop Host.app",
    "/private/var/folders/xy/T/AppTranslocation/ABCD/d/MacDesktop Host.app",
    "/Users/dk/Library/Developer/Xcode/DerivedData/RemoteDesktop/Build/Products/Debug/MacDesktop Host.app",
])
@MainActor func hostReregistersLoginItemOnlyFromAnApplicationsFolder(elsewhere: String) throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed).launchSignedIn()

    let copy = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: elsewhere)
    copy.launchSignedIn()
    #expect(copy.isEnabled)
    #expect(access.actions == [.register])

    let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/MacDesktop Host.app")
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: home.path).launchSignedIn()
    #expect(access.actions == [.register, .unregister, .register])
}

/// Versions before DKS-506 registered the login item without recording where the app was.
@Test @MainActor func hostReregistersLoginItemRegisteredByAnEarlierVersion() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "hostLoginItemInitialized")
    let access = RecordingLoginItemAccess()
    access.status = .enabled

    let upgraded = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    upgraded.launchSignedIn()

    #expect(upgraded.isEnabled)
    #expect(access.actions == [.unregister, .register])
}

@Test @MainActor func hostKeepsLoginItemOffAfterTheAppMoves() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    let first = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: renamedFrom)
    first.launchSignedIn()
    first.setEnabled(false)

    let moved = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    moved.launchSignedIn()

    #expect(!moved.isEnabled)
    #expect(access.actions == [.register, .unregister])
}

@Test @MainActor func hostKeepsTheOldLoginItemWhenUnregisteringItFails() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: renamedFrom).launchSignedIn()
    access.unregistrationFails = true

    let moved = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    moved.launchSignedIn()
    #expect(moved.isEnabled)
    #expect(access.actions == [.register, .unregister])

    // The next launch tries again.
    access.unregistrationFails = false
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed).launchSignedIn()
    #expect(access.actions == [.register, .unregister, .unregister, .register])
}

@Test @MainActor func hostReportsALoginItemLostWhileReregistering() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    HostLoginItemSettings(access: access, defaults: defaults, bundlePath: renamedFrom).launchSignedIn()
    access.statusAfterRegister = .notRegistered
    access.registrationFails = true

    let moved = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    moved.launchSignedIn()

    #expect(access.actions == [.register, .unregister, .register])
    #expect(!moved.isEnabled)
    #expect(moved.updateFailed)
}

@Test @MainActor func hostLoginItemToggleTracksSystemStatusAndOffersApproval() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    access.status = .enabled
    let settings = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)

    #expect(settings.isEnabled)
    settings.setEnabled(false)
    #expect(!settings.isEnabled)
    #expect(settings.approvalPrompt == nil)
    settings.setEnabled(true)
    #expect(settings.isEnabled)
    #expect(access.actions == [.unregister, .register])

    access.status = .requiresApproval
    settings.refresh()
    #expect(!settings.isEnabled)
    let prompt = try #require(settings.approvalPrompt)
    #expect(prompt.message == "需要在系统设置中允许")
    #expect(prompt.buttonTitle == "打开登录项设置…")
    settings.setEnabled(true)
    #expect(access.actions == [.unregister, .register])
    prompt.openSettings()
    #expect(access.actions == [.unregister, .register, .openSettings])

    access.status = .enabled
    settings.refresh()
    #expect(settings.isEnabled)
    #expect(settings.approvalPrompt == nil)
}

@Test(arguments: [false, true])
@MainActor func hostUsesSystemStatusEvenIfLoginItemRegistrationThrows(requiresApproval: Bool) throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    access.statusAfterRegister = requiresApproval ? .requiresApproval : .notRegistered
    access.registrationFails = true
    let settings = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)

    settings.launchSignedIn()

    #expect(access.actions == [.register])
    #expect(!settings.isEnabled)
    #expect((settings.approvalPrompt != nil) == requiresApproval)
    #expect(settings.updateFailed == !requiresApproval)
}

private extension HostLoginItemSettings {
    /// What the host does at a launch where it is signed in (`HostOnboarding`).
    func launchSignedIn() {
        updateOnLaunch()
        turnOnAfterFirstSignIn()
    }
}

/// DKS-521: a login item that could not be registered, or could not be turned off, says which, and its button
/// tries that again.
@Test @MainActor func failedLoginItemUpdateOffersToTryTheSameChangeAgain() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    access.statusAfterRegister = .notRegistered
    access.registrationFails = true
    let settings = HostLoginItemSettings(access: access, defaults: defaults, bundlePath: installed)
    #expect(settings.updateFailure == nil)

    settings.setEnabled(true)
    let notRegistered = try #require(settings.updateFailure)
    #expect(notRegistered.message == "未能注册开机自动启动。")
    #expect(notRegistered.buttonTitle == "重新注册开机自动启动")
    access.statusAfterRegister = .enabled
    access.registrationFails = false
    notRegistered.retry()
    #expect(settings.isEnabled)
    #expect(settings.updateFailure == nil)

    access.unregistrationFails = true
    settings.setEnabled(false)
    let stillOn = try #require(settings.updateFailure)
    #expect(settings.isEnabled)
    #expect(stillOn.message == "未能关闭开机自动启动。")
    #expect(stillOn.buttonTitle == "重新关闭开机自动启动")
    access.unregistrationFails = false
    stillOn.retry()
    #expect(!settings.isEnabled)
    #expect(settings.updateFailure == nil)
    #expect(access.actions == [.register, .register, .unregister, .unregister])
}

@MainActor private final class RecordingLoginItemAccess: HostLoginItemAccess {
    enum Action { case register, unregister, openSettings }
    enum RegistrationError: Error { case denied }

    var status = HostLoginItemStatus.notRegistered
    var statusAfterRegister = HostLoginItemStatus.enabled
    var registrationFails = false
    var unregistrationFails = false
    private(set) var actions: [Action] = []

    func register() throws {
        actions.append(.register)
        status = statusAfterRegister
        if registrationFails { throw RegistrationError.denied }
    }

    func unregister() throws {
        actions.append(.unregister)
        if unregistrationFails { throw RegistrationError.denied }
        status = .notRegistered
    }

    func openSettings() { actions.append(.openSettings) }
}
