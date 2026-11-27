import Foundation
@testable import HostCore
import Testing

@Test @MainActor func hostRegistersLoginItemOnlyOnFirstLaunch() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()

    let firstLaunch = HostLoginItemSettings(access: access, defaults: defaults)
    firstLaunch.registerOnFirstLaunch()
    #expect(firstLaunch.isEnabled)
    #expect(access.actions == [.register])

    access.status = .notRegistered
    let nextLaunch = HostLoginItemSettings(access: access, defaults: defaults)
    nextLaunch.registerOnFirstLaunch()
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

    let firstLaunch = HostLoginItemSettings(access: access, defaults: defaults)
    firstLaunch.registerOnFirstLaunch()
    #expect(access.actions == [.register])
    #expect(!firstLaunch.isEnabled)

    access.statusAfterRegister = .enabled
    access.registrationFails = false
    let nextLaunch = HostLoginItemSettings(access: access, defaults: defaults)
    nextLaunch.registerOnFirstLaunch()
    #expect(nextLaunch.isEnabled)
    #expect(access.actions == [.register, .register])
}

@Test @MainActor func hostLoginItemToggleTracksSystemStatusAndOffersApproval() throws {
    let suite = "HostLoginItemSettingsTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = RecordingLoginItemAccess()
    access.status = .enabled
    let settings = HostLoginItemSettings(access: access, defaults: defaults)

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
    let settings = HostLoginItemSettings(access: access, defaults: defaults)

    settings.registerOnFirstLaunch()

    #expect(access.actions == [.register])
    #expect(!settings.isEnabled)
    #expect((settings.approvalPrompt != nil) == requiresApproval)
    #expect(settings.updateFailed == !requiresApproval)
}

@MainActor private final class RecordingLoginItemAccess: HostLoginItemAccess {
    enum Action { case register, unregister, openSettings }
    enum RegistrationError: Error { case denied }

    var status = HostLoginItemStatus.notRegistered
    var statusAfterRegister = HostLoginItemStatus.enabled
    var registrationFails = false
    private(set) var actions: [Action] = []

    func register() throws {
        actions.append(.register)
        status = statusAfterRegister
        if registrationFails { throw RegistrationError.denied }
    }

    func unregister() throws {
        actions.append(.unregister)
        status = .notRegistered
    }

    func openSettings() { actions.append(.openSettings) }
}
