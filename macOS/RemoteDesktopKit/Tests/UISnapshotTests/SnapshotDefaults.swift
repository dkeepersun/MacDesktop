import Foundation
import Synchronization
import Testing

/// The settings a fixture keeps, in memory only.
///
/// A `UserDefaults` suite leaves a plist in `~/Library/Preferences`. `removePersistentDomain(forName:)` only
/// empties it, and cfprefsd writes a deleted one back after the test process exits, so the fixtures never write to
/// a suite at all: this subclass answers every call the apps make (`object`, `string`, `data`, `bool`, `set`,
/// `removeObject`) from a dictionary.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    /// The suite name is never written; it only marks where a call this class misses would end up.
    init() {
        super.init(suiteName: SnapshotDefaults.prefix + "memory")!
    }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }

    override func set(_ value: Any?, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) { set(nil, forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func set(_ url: URL?, forKey key: String) { set(url?.absoluteString, forKey: key) }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func url(forKey key: String) -> URL? { string(forKey: key).flatMap(URL.init(string:)) }
    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { values } }

    override func register(defaults registrationDictionary: [String: Any]) {
        lock.withLock {
            for (key, value) in registrationDictionary where values[key] == nil { values[key] = value }
        }
    }
}

/// The `UISnapshotTests.*` preferences that earlier versions of these tests left in `~/Library/Preferences`, one
/// `UserDefaults` suite per fixture (DKS-516 review). `.snapshotSuite` deletes them before and after the snapshots;
/// it deletes nothing else.
enum SnapshotDefaults {
    static let prefix = "UISnapshotTests."
    private static let swept = Mutex(false)

    /// Deletes the plists of this prefix. This process never writes one, so cfprefsd holds none of them and does
    /// not write them back.
    static func deleteLeftovers() {
        let preferences = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Preferences", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: preferences.path)) ?? []
        for file in files where file.hasPrefix(prefix) && file.hasSuffix(".plist") {
            try? FileManager.default.removeItem(at: preferences.appending(path: file))
        }
    }

    /// Once per process, before the first suite of snapshots.
    static func deleteLeftoversOnce() {
        let first = swept.withLock { swept in
            defer { swept = true }
            return !swept
        }
        if first { deleteLeftovers() }
    }
}

/// Sets up the test process for a suite of snapshots: Chinese formats, and no `UISnapshotTests.*` preferences
/// left behind (see `SnapshotDefaults`).
struct SnapshotSuite: SuiteTrait, TestScoping {
    let isRecursive = false

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        Self.useChineseFormats()
        SnapshotDefaults.deleteLeftoversOnce()
        defer { SnapshotDefaults.deleteLeftovers() }
        try await function()
    }

    /// Foundation's formatters (dates, numbers) follow the process's language, not SwiftUI's `locale`: the apps run
    /// in Chinese, so the snapshots do too. The argument domain lives only as long as the process. Strings
    /// Foundation localizes by bundle, such as `ByteCountFormatter`'s 「Zero KB」, stay English: the test bundle has
    /// no Chinese localization.
    private static func useChineseFormats() {
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleLanguages"] = ["zh-Hans"]
        arguments["AppleLocale"] = "zh_CN"
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}

extension Trait where Self == SnapshotSuite {
    static var snapshotSuite: Self { Self() }
}
