import Foundation
@testable import HostCore
import Security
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
        #expect(mac.uninstaller(role).leftovers(in: report).isEmpty)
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
        // The user has only the app, not `docs/uninstall.md` (DKS-600): what stayed is listed with full paths and
        // the commands that remove it, and the folder can be shown in the Finder.
        let leftovers = mac.uninstaller(.host).leftovers(in: report)
        #expect(leftovers == [
            UninstallLeftover(line: "登录项：系统设置 › 通用 › 登录项与扩展，在「登录时打开」里移除 MacDesktop Host"),
            UninstallLeftover(line: "security delete-generic-password -s com.dkeepersun.macdesktop.host -a deviceCredential"),
            UninstallLeftover(line: "/Users/uninstall-test/Library/Caches/com.dkeepersun.macdesktop.host",
                              file: Self.home.appending(path: caches)),
        ])
        #expect(!leftovers.contains { $0.line.contains("docs/") })
    }

    /// Preferences that stayed are removed with `defaults delete`, not by deleting the plist `cfprefsd` keeps.
    @Test func preferencesThatStayedGoWithDefaultsDelete() {
        let mac = FakeMac(Written(), loginItemRegistered: false)
        let report = UninstallReport(failedItems: [.preferences(domain: Device.Role.controller.bundleIdentifier)],
                                     appTrashed: true)
        #expect(mac.uninstaller(.controller).leftovers(in: report)
            == [UninstallLeftover(line: "defaults delete com.dkeepersun.macdesktop.controller")])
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
        #expect(report.failedItems.isEmpty)
    }

    /// An app that could not go to the Trash is listed with its full path, to show in the Finder and drag there.
    @Test func anAppThatStayedIsListedWithItsPath() {
        let mac = FakeMac(Written(), loginItemRegistered: false)
        let leftovers = mac.uninstaller(.host).leftovers(in: UninstallReport(failedItems: [], appTrashed: false))
        #expect(leftovers == [UninstallLeftover(line: "/Applications/MacDesktop Test.app（请拖到废纸篓）", file: Self.app)])
    }

    // MARK: The keychain query (DKS-600)

    /// The query that deletes an item, and that the stores read and write it with, is exactly class, service and
    /// account. Without the account, `SecItemDelete` would delete every item of the service; the fake keychain
    /// above deletes by `KeychainItem`, so only these tests see the query.
    @Test(arguments: [Device.Role.host, .controller])
    func keychainQueryIsExactlyClassServiceAndAccount(role: Device.Role) {
        for item in [KeychainItem.deviceCredential(for: role), .shareCode(for: role)] {
            let expected: NSDictionary = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: role.bundleIdentifier,
                kSecAttrAccount as String: item.account,
            ]
            #expect(NSDictionary(dictionary: item.query) == expected, "\(item)")
            #expect(item.query.count == 3, "\(item)")
        }
    }

    /// The system keychain deletes with that query and nothing else; a missing item counts as deleted. The query
    /// goes to a recorder, never to `SecItemDelete`.
    @Test func systemKeychainDeletesOneItemByClassServiceAndAccount() {
        let queries = QueryRecorder()
        let item = KeychainItem.shareCode(for: .controller)
        for (status, deleted) in [(errSecSuccess, true), (errSecItemNotFound, true), (errSecAuthFailed, false)] {
            let keychain = SystemUninstallKeychain { query in
                queries.append(query as NSDictionary)
                return status
            }
            #expect(keychain.delete(item) == deleted, "\(status)")
        }
        let expected: NSDictionary = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.dkeepersun.macdesktop.controller",
            kSecAttrAccount as String: "shareCode",
        ]
        #expect(queries.all == [expected, expected, expected])
    }

    final class QueryRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var queries: [NSDictionary] = []
        var all: [NSDictionary] { lock.withLock { queries } }
        func append(_ query: NSDictionary) { lock.withLock { queries.append(query) } }
    }

    // MARK: Sparkle's barrier (DKS-600)

    /// `Library/Caches/<bundle id>`, with the update Sparkle's installer would put in place of the app after it
    /// exits, goes before the app moves to the Trash, and the app moves last.
    @Test(arguments: [Device.Role.host, .controller])
    func cachesGoBeforeTheAppMoves(role: Device.Role) throws {
        let mac = FakeMac(try Self.written(by: role), Written(), loginItemRegistered: true)

        _ = mac.uninstaller(role).run()

        let operations = mac.fileSystem.operations
        let cachesPath = mac.fileSystem.absolute("Library/Caches/\(role.bundleIdentifier)")
        let caches = try #require(operations.firstIndex(of: "remove \(cachesPath)"), "\(operations)")
        let trash = try #require(operations.firstIndex(of: "trash \(Self.app.path(percentEncoded: false))"))
        #expect(caches < trash, "\(operations)")
        #expect(trash == operations.count - 1, "\(operations)")
    }

    // MARK: The steps after the user confirmed (DKS-600)

    /// The windows close and the update stops before signing out, so no window shows the sign-in and no update
    /// quits the app; the diagnostics finish before their folder goes; with nothing left behind, no notice.
    @Test(.timeLimit(.minutes(1)), arguments: [Device.Role.host, .controller])
    func stepsRunInOrder(role: Device.Role) async throws {
        let mac = FakeMac(try Self.written(by: role), Written(), loginItemRegistered: role == .host)
        let log = StepLog()
        mac.fileSystem.onOperation = { log.record($0.hasPrefix("trash") ? "trash" : "remove") }

        let report = await mac.sequence(role, log: log).run()

        #expect(report == UninstallReport(failedItems: [], appTrashed: true))
        let steps = log.steps.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
        #expect(steps == ["close windows", "stop updates", "sign out", "finish diagnostics", "remove", "trash"])
    }

    /// While the notice is up the run loop turns, and AppKit or the URL loading system may write again what went:
    /// it goes again once the notice closes. The app does not go to the Trash twice.
    @Test(.timeLimit(.minutes(1))) func whatCameBackWhileTheNoticeWasUpGoesAgain() async throws {
        let role = Device.Role.host
        let mac = FakeMac(try Self.written(by: role), Written(), loginItemRegistered: true)
        mac.loginItem.fails = true
        let log = StepLog()
        let savedState = "Library/Saved Application State/\(role.bundleIdentifier).savedState/windows.plist"
        let cache = "Library/Caches/\(role.bundleIdentifier)/Cache.db"
        var shown: [[UninstallLeftover]] = []
        var sequence = mac.sequence(role, log: log)
        sequence.showLeftovers = { leftovers in
            shown.append(leftovers)
            mac.fileSystem.paths.formUnion([savedState, cache].map(mac.fileSystem.absolute))
            mac.preferences.domains[role.bundleIdentifier] = ["NSWindow Frame": "0 0 100 100"]
        }

        let report = await sequence.run()

        #expect(report.failedItems == [.loginItem])
        #expect(shown.count == 1)
        #expect(!mac.fileSystem.exists(savedState))
        #expect(!mac.fileSystem.exists(cache))
        #expect(mac.preferences.domains.isEmpty)
        #expect(mac.fileSystem.trashed == [Self.app.path(percentEncoded: false)])
    }

    @MainActor final class StepLog {
        private(set) var steps: [String] = []
        func record(_ step: String) { steps.append(step) }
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

    /// On a host that is not signed in the alert says it skips signing out, not that the Go service cannot be
    /// reached (DKS-600).
    @Test func hostThatIsNotSignedInSkipsSigningOut() {
        let notSignedIn = AppUninstall.information(for: .host, signOut: .notSignedIn)
        #expect(notSignedIn.hasPrefix("这台 Mac 没有登录，跳过退出登录。会关闭开机自动启动"))
        #expect(!notSignedIn.contains("Go 服务"))
        #expect(!notSignedIn.contains("分享码失效"))
        #expect(!notSignedIn.contains("然后"))
        // The controller always signs out.
        #expect(AppUninstall.information(for: .controller, signOut: .notSignedIn)
            == AppUninstall.information(for: .controller))
    }

    /// What the host can sign out of: nothing without a credential or once the Go service took it.
    @Test func hostSignOutFollowsTheCredentialAndTheConnection() {
        let credential = StoredDeviceCredential(credential: "secret", accountID: "account", email: "dk@example.com",
                                                serverAddress: "https://go.example.com")
        let states: [HostGoServiceConnectionState] = [
            .connecting, .connected, .reconnecting(reason: "断网"), .unavailable(reason: "断网"),
            .upgradeRequired(minimumAppVersion: nil), .signedOut, .accountRequired,
        ]
        for state in states {
            #expect(UninstallSignOut(credential: nil, connectionState: state) == .notSignedIn, "\(state)")
        }
        #expect(states.map { UninstallSignOut(credential: credential, connectionState: $0) }
            == [.unreachable, .signedIn, .unreachable, .unreachable, .unreachable, .notSignedIn, .notSignedIn])
    }

    @Test func menuTitlesAndAlertWording() {
        #expect(AppUninstall.menuTitle(for: .host) == "卸载 MacDesktop Host…")
        #expect(AppUninstall.menuTitle(for: .controller) == "卸载 MacDesktop Controller…")
        let host = AppUninstall.information(for: .host)
        #expect(host.hasPrefix("会先退出登录：主机离线，分享码失效。"))
        #expect(host.contains("关闭开机自动启动"))
        #expect(host.contains("屏幕录制和辅助功能的授权要你在系统设置里自己移除"))
        #expect(!host.contains("连不上"))
        let offline = AppUninstall.information(for: .host, signOut: .unreachable)
        #expect(offline.hasPrefix("现在连不上 Go 服务"))
        #expect(offline.contains("仍然可以卸载"))
        let controller = AppUninstall.information(for: .controller, signOut: .unreachable)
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

        /// The steps after the user confirmed, each one logged; the notice is only logged, never shown.
        func sequence(_ role: Device.Role, log: StepLog) -> UninstallSequence {
            UninstallSequence(
                closeWindows: { log.record("close windows") }, stopUpdates: { log.record("stop updates") },
                signOut: { await Task.yield(); log.record("sign out") },
                finishPendingWork: { await Task.yield(); log.record("finish diagnostics") },
                uninstaller: uninstaller(role),
                showLeftovers: { _ in log.record("notice") }
            )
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
        /// What was asked, in order: `remove <path>` and `trash <path>`.
        var operations: [String] = []
        var onOperation: (String) -> Void = { _ in }

        init(home: URL) { self.home = home }

        private func record(_ operation: String) {
            operations.append(operation)
            onOperation(operation)
        }

        func absolute(_ relative: String) -> String { home.appending(path: relative).path(percentEncoded: false) }
        func exists(_ relative: String) -> Bool { paths.contains(absolute(relative)) }

        func removeItem(at url: URL) throws {
            var path = url.path(percentEncoded: false)
            if path.count > 1, path.hasSuffix("/") { path.removeLast() }
            record("remove \(path)")
            if failing.contains(path) { throw CocoaError(.fileWriteNoPermission) }
            paths = paths.filter { $0 != path && !$0.hasPrefix(path + "/") }
        }

        func moveToTrash(_ url: URL) throws {
            let path = url.path(percentEncoded: false)
            record("trash \(path)")
            guard paths.contains(where: { $0.hasPrefix(path + "/") }) else { throw CocoaError(.fileNoSuchFile) }
            paths = paths.filter { !$0.hasPrefix(path + "/") }
            trashed.append(path)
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
