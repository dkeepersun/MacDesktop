import Foundation
@testable import HostCore
@testable import RemoteCore
import Testing

/// DKS-594: 「卸载…」 removes everything an app writes outside its bundle, and nothing of the other app's or anyone
/// else's. Everything here is fake: a home folder that is only a set of paths, a keychain, preferences and a login
/// item in memory. Nothing touches this Mac's keychain, `~/Library` or login items.
@Suite @MainActor struct AppUninstallTests {
    private static let home = URL(filePath: "/Users/uninstall-test", directoryHint: .isDirectory)
    private static let app = URL(filePath: "/Applications/MacDesktop Test.app", directoryHint: .notDirectory)

    /// What `role` writes, named by the code that writes it where it can, not by the uninstall list: a list that
    /// misses one of them leaves it behind, and the tests fail.
    private static func written(by role: Device.Role) throws -> Written {
        let id = role.bundleIdentifier
        let debugLog = try relativeToHome(DiagnosticExporter.debugLogDirectory(for: role))
        var files = [
            "\(debugLog)/\(DiagnosticExporter.checkpointFileName)",
            "\(debugLog)/1764662400.log",
            // Sparkle's downloaded update and installer, and the URL cache.
            "Library/Caches/\(id)/org.sparkle-project.Sparkle/PersistentDownloads/update.zip",
            "Library/Caches/\(id)/org.sparkle-project.Sparkle/Installation/Autoupdate",
            "Library/Caches/\(id)/Cache.db",
            // What the URL loading system and AppKit keep for the app.
            "Library/HTTPStorages/\(id)/httpstorages.sqlite",
            "Library/HTTPStorages/\(id).binarycookies",
            "Library/Saved Application State/\(id).savedState/windows.plist",
        ]
        if role == .host { files.append(try relativeToHome(SessionDisplayModes.standardRecordURL)) }
        return Written(
            keychain: [.deviceCredential(for: role), .shareCode(for: role)],
            domains: [id: ["installationID": UUID().uuidString, "SUEnableAutomaticChecks": "1"]],
            files: Set(files)
        )
    }

    /// Things the app must leave: the other app's, and other apps' and the user's.
    private static func others(than role: Device.Role) throws -> Written {
        let other = try written(by: role == .host ? .controller : .host)
        let id = role.bundleIdentifier
        return Written(
            keychain: other.keychain.union([
                KeychainItem(service: "com.example.other", account: "deviceCredential"),
                KeychainItem(service: "\(id).helper", account: "shareCode"),
            ]),
            domains: other.domains.merging(["com.example.other": ["installationID": "other"],
                                            "\(id).helper": ["key": "value"]]) { $1 },
            files: other.files.union([
                // Their names start with this app's bundle identifier.
                "Library/Caches/\(id).helper/data",
                "Library/Application Support/\(id).helper/data",
                "Library/HTTPStorages/\(id).helper.binarycookies",
                // The user's: received files and exported diagnostics.
                "Downloads/远程桌面/季度报告.key",
                "Desktop/主机-0.4.0-2026-12-02_10-00-00Z.zip",
                "Library/Caches/com.example.other/Cache.db",
            ])
        )
    }

    @Test(arguments: [Device.Role.host, .controller])
    func removesWhatTheAppWroteAndNothingElse(role: Device.Role) throws {
        let own = try Self.written(by: role), others = try Self.others(than: role)
        let mac = FakeMac(own, others, loginItemRegistered: true)

        let report = mac.uninstaller(role).run()

        #expect(report == UninstallReport(failedItems: [], appTrashed: true))
        #expect(AppUninstall.problems(in: report) == nil)
        // Everything of its own went…
        #expect(mac.keychain.items.isDisjoint(with: own.keychain), "钥匙串里还剩 \(mac.keychain.items.intersection(own.keychain))")
        for domain in own.domains.keys { #expect(mac.preferences.domains[domain] == nil, "偏好设置 \(domain) 还在") }
        let leftOver = own.files.filter { mac.fileSystem.exists($0) }
        #expect(leftOver.isEmpty, "没删掉：\(leftOver.sorted())")
        #expect(mac.fileSystem.trashed == [Self.app.path(percentEncoded: false)])
        // …and nothing else did.
        #expect(mac.keychain.items == others.keychain)
        #expect(mac.preferences.domains == others.domains)
        #expect(mac.fileSystem.paths == Set(others.files.map(mac.fileSystem.absolute)))
        // Only the host has a login item; the controller does not touch the host's.
        #expect(mac.loginItem.registered == (role == .controller))
        #expect(mac.loginItem.unregisterCalls == (role == .host ? 1 : 0))
    }

    /// One item that cannot be removed does not stop the others, and the user learns which one stayed.
    @Test func keepsGoingAfterAFailureAndSaysWhatStayed() throws {
        let own = try Self.written(by: .host)
        let mac = FakeMac(own, Written(), loginItemRegistered: true)
        mac.keychain.failing = [.deviceCredential(for: .host)]
        let caches = "Library/Caches/\(Device.Role.host.bundleIdentifier)"
        mac.fileSystem.failing = [mac.fileSystem.absolute(caches)]
        mac.loginItem.fails = true

        let report = mac.uninstaller(.host).run()

        #expect(report.failedItems == [.loginItem, .keychainItem(.deviceCredential(for: .host)), .homeItem(caches)])
        #expect(report.appTrashed)
        #expect(mac.keychain.items == [.deviceCredential(for: .host)])
        #expect(mac.preferences.domains.isEmpty)
        #expect(mac.fileSystem.paths.allSatisfy { $0.hasPrefix(mac.fileSystem.absolute(caches) + "/") })
        let problems = try #require(AppUninstall.problems(in: report))
        #expect(problems.contains("没能删除 com.dkeepersun.macdesktop.host / deviceCredential"))
        #expect(problems.contains("没能删除 ~/\(caches)"))
        #expect(!problems.contains("废纸篓"))
    }

    /// A build run from somewhere else than an app bundle, like these tests, is not moved to the Trash.
    @Test func trashesOnlyAnAppBundle() throws {
        let mac = FakeMac(try Self.written(by: .controller), Written(), loginItemRegistered: false)
        let report = AppUninstaller(
            role: .controller, homeDirectory: Self.home, appBundle: URL(filePath: "/tmp/build/debug/Controller"),
            keychain: mac.keychain, preferences: mac.preferences, fileSystem: mac.fileSystem, loginItem: mac.loginItem
        ).run()
        #expect(!report.appTrashed)
        #expect(mac.fileSystem.trashed.isEmpty)
        #expect(try #require(AppUninstall.problems(in: report)).contains("没能把 App 移到废纸篓"))
    }

    /// `docs/uninstall.md` lists the same items in the same order, so the manual steps and the code do not drift
    /// apart: a row more or less on either side fails.
    @Test(arguments: [Device.Role.host, .controller])
    func theDocumentListsTheSameItems(role: Device.Role) throws {
        let document = try String(contentsOf: Self.repository.appending(path: "docs/uninstall.md"), encoding: .utf8)
        let begin = try #require(document.range(of: "<!-- uninstall-items:\(role.rawValue) -->"))
        let end = try #require(document.range(of: "<!-- /uninstall-items:\(role.rawValue) -->"))
        let rows = document[begin.upperBound..<end.lowerBound].split(separator: "\n")
            .filter { $0.hasPrefix("| `") }
            .map { row in row.split(separator: "`", omittingEmptySubsequences: false)[1] }
        #expect(rows.map(String.init) == AppUninstall.items(for: role).map(\.documentedName))
    }

    /// The bundle identifiers the list is named after are the apps' own.
    @Test func bundleIdentifiersAreTheProjects() throws {
        let project = try String(contentsOf: Self.repository.appending(path: "macOS/RemoteDesktop.xcodeproj/project.pbxproj"),
                                 encoding: .utf8)
        let identifiers = Set(project.split(separator: "\n").compactMap { line -> String? in
            guard let range = line.range(of: "PRODUCT_BUNDLE_IDENTIFIER = ") else { return nil }
            return String(line[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "; ")))
        })
        #expect(identifiers == [Device.Role.host.bundleIdentifier, Device.Role.controller.bundleIdentifier])
    }

    @Test func menuTitlesAndAlertWording() {
        #expect(AppUninstall.menuTitle(for: .host) == "卸载 MacDesktop Host…")
        #expect(AppUninstall.menuTitle(for: .controller) == "卸载 MacDesktop Controller…")
        let host = AppUninstall.information(for: .host)
        #expect(host.hasPrefix("会先退出登录：主机离线，分享码失效。"))
        #expect(host.contains("关闭开机自动启动"))
        #expect(host.contains("屏幕录制和辅助功能的授权要你在系统设置里自己移除"))
        #expect(!host.contains("连不上"))
        let offline = AppUninstall.information(for: .host, goServiceReachable: false)
        #expect(offline.hasPrefix("现在连不上 Go 服务"))
        #expect(offline.contains("仍然可以卸载"))
        let controller = AppUninstall.information(for: .controller, goServiceReachable: false)
        #expect(controller.hasPrefix("会先结束当前会话并退出登录。"))
        #expect(!controller.contains("开机自动启动"))
        #expect(!controller.contains("分享码失效"))
        #expect(AppUninstall.privacySettings(for: .host) == [.screenRecording, .accessibility])
        #expect(AppUninstall.privacySettings(for: .controller) == [.accessibility])
    }

    private static var repository: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    /// `url`'s path under this user's home folder: only the name, nothing there is read.
    private static func relativeToHome(_ url: URL) throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        let path = url.path(percentEncoded: false)
        try #require(path.hasPrefix(home), "\(path) 不在个人文件夹里")
        return String(path.dropFirst(home.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Keychain items, preference domains and files relative to the home folder.
    struct Written {
        var keychain: Set<KeychainItem> = []
        var domains: [String: [String: String]] = [:]
        var files: Set<String> = []
    }

    /// This Mac, faked: what the app and the others wrote.
    @MainActor final class FakeMac {
        let keychain = FakeKeychain()
        let preferences = FakePreferences()
        let fileSystem = FakeFileSystem(home: AppUninstallTests.home)
        let loginItem: FakeLoginItem

        init(_ written: Written..., loginItemRegistered: Bool) {
            loginItem = FakeLoginItem(registered: loginItemRegistered)
            for part in written {
                keychain.items.formUnion(part.keychain)
                preferences.domains.merge(part.domains) { $1 }
                fileSystem.paths.formUnion(part.files.map(fileSystem.absolute))
            }
            fileSystem.paths.insert(AppUninstallTests.app.appending(path: "Contents/Info.plist").path(percentEncoded: false))
        }

        func uninstaller(_ role: Device.Role) -> AppUninstaller {
            AppUninstaller(role: role, homeDirectory: AppUninstallTests.home, appBundle: AppUninstallTests.app,
                           keychain: keychain, preferences: preferences, fileSystem: fileSystem, loginItem: loginItem)
        }
    }

    final class FakeKeychain: UninstallKeychain {
        var items: Set<KeychainItem> = []
        var failing: Set<KeychainItem> = []

        func delete(_ item: KeychainItem) -> Bool {
            guard !failing.contains(item) else { return false }
            items.remove(item)
            return true
        }
    }

    final class FakePreferences: UninstallPreferences {
        var domains: [String: [String: String]] = [:]

        func removeDomain(_ domain: String) { domains[domain] = nil }
    }

    /// Files and folders as absolute paths: a folder is the prefix of the paths in it.
    final class FakeFileSystem: UninstallFileSystem {
        let home: URL
        var paths: Set<String> = []
        var failing: Set<String> = []
        var trashed: [String] = []

        init(home: URL) { self.home = home }

        func absolute(_ relative: String) -> String { home.appending(path: relative).path(percentEncoded: false) }
        func exists(_ relative: String) -> Bool { paths.contains(absolute(relative)) }

        func removeItem(at url: URL) throws {
            var path = url.path(percentEncoded: false)
            if path.count > 1, path.hasSuffix("/") { path.removeLast() }
            if failing.contains(path) { throw CocoaError(.fileWriteNoPermission) }
            paths = paths.filter { $0 != path && !$0.hasPrefix(path + "/") }
        }

        func moveToTrash(_ url: URL) throws {
            try removeItem(at: url)
            trashed.append(url.path(percentEncoded: false))
        }
    }

    @MainActor final class FakeLoginItem: UninstallLoginItem {
        var registered: Bool
        var fails = false
        var unregisterCalls = 0

        init(registered: Bool) { self.registered = registered }

        func unregister() throws {
            unregisterCalls += 1
            if fails { throw CocoaError(.fileWriteNoPermission) }
            registered = false
        }
    }
}
