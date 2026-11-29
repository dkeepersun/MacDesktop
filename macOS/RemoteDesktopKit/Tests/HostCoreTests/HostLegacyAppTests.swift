import Foundation
@testable import HostCore
import Testing

private let legacy = URL(fileURLWithPath: "/Applications/Host.app")
private let installed = URL(fileURLWithPath: "/Applications/MacDesktop Host.app")

@Test @MainActor func hostAsksToRemoveTheHostAppLeftFromBeforeTheRename() throws {
    let files = FakeApplications(["/Applications/Host.app": "com.dkeepersun.macdesktop.host"])
    let check = HostLegacyApp(files: files, currentBundle: installed)

    #expect(check.isPresent)
    #expect(check.message == "「应用程序」里还有改名前的旧主机 Host.app，请移到废纸篓，免得装着两个主机。")
    #expect(check.buttonTitle == "移到废纸篓")
    #expect(check.failure == nil)
}

@Test @MainActor func hostIgnoresAnotherAppNamedHost() {
    let files = FakeApplications(["/Applications/Host.app": "com.example.host"])
    #expect(!HostLegacyApp(files: files, currentBundle: installed).isPresent)
}

@Test @MainActor func hostWithoutAnOldCopyShowsNothing() {
    #expect(!HostLegacyApp(files: FakeApplications([:]), currentBundle: installed).isPresent)
}

@Test @MainActor func hostRunningFromHostAppDoesNotAskToRemoveItself() {
    let files = FakeApplications(["/Applications/Host.app": "com.dkeepersun.macdesktop.host"])
    #expect(!HostLegacyApp(files: files, currentBundle: legacy).isPresent)
    // Bundle.main.bundleURL ends with a slash.
    #expect(!HostLegacyApp(files: files, currentBundle: URL(string: "file:///Applications/Host.app/")!).isPresent)
}

@Test @MainActor func hostMovesTheOldCopyToTheTrash() {
    let files = FakeApplications(["/Applications/Host.app": "com.dkeepersun.macdesktop.host"])
    let check = HostLegacyApp(files: files, currentBundle: installed)

    check.moveToTrash()

    #expect(files.trashed == [legacy])
    #expect(!check.isPresent)
    #expect(check.failure == nil)
}

@Test @MainActor func hostExplainsWhenTheOldCopyCannotBeTrashed() {
    let files = FakeApplications(["/Applications/Host.app": "com.dkeepersun.macdesktop.host"])
    files.trashFails = true
    let check = HostLegacyApp(files: files, currentBundle: installed)

    check.moveToTrash()

    #expect(check.isPresent)
    #expect(check.failure == "没能移到废纸篓，请在访达里手动删除 Host.app。")
}

@Test @MainActor func hostNoticeGoesAwayWhenTheOldCopyIsDeletedInFinder() {
    let files = FakeApplications(["/Applications/Host.app": "com.dkeepersun.macdesktop.host"])
    let check = HostLegacyApp(files: files, currentBundle: installed)

    files.bundles = [:]
    check.refresh()

    #expect(!check.isPresent)
}

@MainActor private final class FakeApplications: HostLegacyAppFiles {
    enum TrashError: Error { case denied }

    var bundles: [String: String]
    var trashFails = false
    private(set) var trashed: [URL] = []

    init(_ bundles: [String: String]) { self.bundles = bundles }

    func bundleIdentifier(at url: URL) -> String? { bundles[url.path] }

    func moveToTrash(_ url: URL) throws {
        if trashFails { throw TrashError.denied }
        trashed.append(url)
        bundles[url.path] = nil
    }
}
