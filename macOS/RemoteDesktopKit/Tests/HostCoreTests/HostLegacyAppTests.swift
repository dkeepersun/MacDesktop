import Foundation
@testable import HostCore
import Testing

private let home = URL(fileURLWithPath: "/Users/someone")
private let legacy = URL(fileURLWithPath: "/Applications/Host.app")
private let userLegacy = URL(fileURLWithPath: "/Users/someone/Applications/Host.app")
private let installed = URL(fileURLWithPath: "/Applications/MacDesktop Host.app")
private let hostID = "com.dkeepersun.macdesktop.host"

@MainActor private func check(_ system: FakeLegacySystem, running current: URL = installed) -> HostLegacyApp {
    HostLegacyApp(system: system, currentBundle: current, homeDirectory: home)
}

@Test @MainActor func hostAsksToRemoveTheHostAppLeftFromBeforeTheRename() {
    let legacyApp = check(FakeLegacySystem(["/Applications/Host.app": hostID]))

    #expect(legacyApp.isPresent)
    #expect(legacyApp.message == "「应用程序」里还有改名前的旧主机 Host.app，请移到废纸篓，免得装着两个主机。")
    #expect(legacyApp.buttonTitle == "移到废纸篓")
    #expect(legacyApp.failure == nil)
}

@Test @MainActor func hostFindsTheOldCopyInTheUsersApplicationsFolder() {
    let system = FakeLegacySystem(["/Users/someone/Applications/Host.app": hostID])
    let legacyApp = check(system)
    #expect(legacyApp.isPresent)

    legacyApp.perform()

    #expect(system.trashed == [userLegacy])
    #expect(!legacyApp.isPresent)
}

@Test @MainActor func hostIgnoresAnotherAppNamedHost() {
    #expect(!check(FakeLegacySystem(["/Applications/Host.app": "com.example.host"])).isPresent)
}

@Test @MainActor func hostWithoutAnOldCopyShowsNothing() {
    #expect(!check(FakeLegacySystem([:])).isPresent)
}

@Test @MainActor func hostRunningFromHostAppDoesNotAskToRemoveItself() {
    let system = FakeLegacySystem(["/Applications/Host.app": hostID])
    #expect(!check(system, running: legacy).isPresent)
    // Bundle.main.bundleURL ends with a slash.
    #expect(!check(system, running: URL(string: "file:///Applications/Host.app/")!).isPresent)
}

@Test @MainActor func hostMovesTheOldCopyToTheTrash() {
    let system = FakeLegacySystem(["/Applications/Host.app": hostID])
    let legacyApp = check(system)

    legacyApp.perform()

    #expect(system.trashed == [legacy])
    #expect(!legacyApp.isPresent)
    #expect(legacyApp.failure == nil)
}

@Test @MainActor func hostExplainsWhenTheOldCopyCannotBeTrashed() {
    let system = FakeLegacySystem(["/Applications/Host.app": hostID])
    system.trashFails = true
    let legacyApp = check(system)

    legacyApp.perform()

    #expect(legacyApp.isPresent)
    #expect(legacyApp.failure == "没能移到废纸篓，请在访达里手动删除 Host.app。")
}

@Test @MainActor func hostNoticeGoesAwayWhenTheOldCopyIsDeletedInFinder() {
    let system = FakeLegacySystem(["/Applications/Host.app": hostID])
    let legacyApp = check(system)

    system.bundles = [:]
    legacyApp.refresh()

    #expect(!legacyApp.isPresent)
}

/// Two hosts with the same installation ID must not be online at once, and a running app should not be trashed.
@Test @MainActor func hostQuitsARunningOldCopyBeforeTrashingIt() {
    let system = FakeLegacySystem(["/Applications/Host.app": hostID])
    system.running = [legacy]
    let legacyApp = check(system)

    #expect(legacyApp.isRunning)
    #expect(legacyApp.message == "旧版主机 Host.app 正在运行，先退出它，再移到废纸篓。")
    #expect(legacyApp.buttonTitle == "退出旧版主机")

    legacyApp.perform()
    #expect(system.quitRequests == [legacy])
    #expect(system.trashed.isEmpty)

    // Still shutting down.
    legacyApp.refresh()
    #expect(system.trashed.isEmpty)
    #expect(legacyApp.isRunning)

    system.running = []
    legacyApp.refresh()
    #expect(system.trashed == [legacy])
    #expect(!legacyApp.isPresent)
}

@Test @MainActor func hostExplainsWhenTheOldCopyRefusesToQuit() {
    let system = FakeLegacySystem(["/Applications/Host.app": hostID])
    system.running = [legacy]
    system.quitAccepted = false
    let legacyApp = check(system)

    legacyApp.perform()
    system.running = []
    legacyApp.refresh()

    #expect(legacyApp.failure == nil)
    #expect(system.trashed.isEmpty)
    #expect(legacyApp.buttonTitle == "移到废纸篓")
}

@Test @MainActor func hostReportsAnOldCopyThatDoesNotQuit() {
    let system = FakeLegacySystem(["/Applications/Host.app": hostID])
    system.running = [legacy]
    system.quitAccepted = false
    let legacyApp = check(system)

    legacyApp.perform()

    #expect(legacyApp.isRunning)
    #expect(legacyApp.failure == "旧版主机没有退出，请在它的菜单栏面板里点「退出主机」。")
    #expect(system.trashed.isEmpty)
}

@MainActor private final class FakeLegacySystem: HostLegacyAppSystem {
    enum TrashError: Error { case denied }

    var bundles: [String: String]
    var running: [URL] = []
    var trashFails = false
    var quitAccepted = true
    private(set) var trashed: [URL] = []
    private(set) var quitRequests: [URL] = []

    init(_ bundles: [String: String]) { self.bundles = bundles }

    func bundleIdentifier(at url: URL) -> String? { bundles[url.path] }

    func isRunning(at url: URL) -> Bool { running.contains(url) }

    func quit(at url: URL) -> Bool {
        quitRequests.append(url)
        return quitAccepted
    }

    func moveToTrash(_ url: URL) throws {
        if trashFails { throw TrashError.denied }
        trashed.append(url)
        bundles[url.path] = nil
    }
}
