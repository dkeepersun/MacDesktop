import Foundation
import Synchronization

/// Settings a test keeps, in memory only.
///
/// A `UserDefaults` suite leaves a plist in `~/Library/Preferences`. `removePersistentDomain(forName:)` only
/// empties it, and cfprefsd writes a deleted one back after the test process exits, so tests never write to a
/// suite at all: this subclass answers every call the apps make (`object`, `string`, `data`, `bool`, `set`,
/// `removeObject`) from a dictionary (DKS-516, DKS-562).
///
/// The first one a test process makes also deletes the plists earlier versions of the tests left behind, then
/// again when the process exits (see `TestPreferences`).
public final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    /// The suite name is never written; it only marks where a call this class misses would end up.
    public init() {
        TestPreferences.deleteLeftoversBeforeAndAfter()
        super.init(suiteName: TestPreferences.memorySuite)!
    }

    public override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }

    /// Like `UserDefaults`, which throws `NSInvalidArgumentException`, takes property list values only.
    public override func set(_ value: Any?, forKey key: String) {
        if let value {
            precondition(PropertyListSerialization.propertyList(value, isValidFor: .binary),
                         "\(key): \(type(of: value)) is not a property list value")
        }
        lock.withLock { values[key] = value }
    }

    public override func removeObject(forKey key: String) { set(nil, forKey: key) }
    public override func set(_ value: Bool, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    public override func set(_ value: Int, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    public override func set(_ value: Double, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    public override func set(_ value: Float, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    public override func set(_ url: URL?, forKey key: String) { set(url?.absoluteString, forKey: key) }
    public override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    public override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    public override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    public override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    public override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    public override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    public override func double(forKey key: String) -> Double {
        (object(forKey: key) as? NSNumber)?.doubleValue ?? 0
    }
    public override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    public override func url(forKey key: String) -> URL? { string(forKey: key).flatMap(URL.init(string:)) }
    public override func dictionaryRepresentation() -> [String: Any] { lock.withLock { values } }

    public override func register(defaults registrationDictionary: [String: Any]) {
        lock.withLock {
            for (key, value) in registrationDictionary where values[key] == nil { values[key] = value }
        }
    }
}

/// The preferences earlier versions of the tests left in `~/Library/Preferences`: one `UserDefaults` suite per
/// test, named by a prefix and a UUID (DKS-562). Only plists whose names start with one of `prefixes` are deleted;
/// the apps' own preferences (`com.dkeepersun.*`) and every other app's are never touched.
public enum TestPreferences {
    /// Where a call `MemoryDefaults` misses would end up. Never written.
    static let memorySuite = "RemoteDesktopKitTests.memory"

    /// Each test's suite prefix, separator included.
    static let prefixes = [
        "ControllerSettingsTests-",
        "HostLoginItemSettingsTests.",
        "HostOnboardingTests.",
        "HostThumbnailTests-",
        "RemoteDesktopKitTests.",
        "SessionToolbarTests.",
        "SessionWindowAppKitTest.",
        "SessionWindowTests.",
        "UISnapshotTests.",
    ]

    private static let scheduled = Mutex(false)

    /// `~/Library/Preferences`, where `UserDefaults` suites are written.
    public static let userPreferences = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Preferences", directoryHint: .isDirectory)

    private static func isLeftover(_ file: String) -> Bool {
        file.hasSuffix(".plist") && prefixes.contains { file.hasPrefix($0) }
    }

    /// Deletes the leftover plists in `directory`: regular files only, never a directory or a symbolic link (whose
    /// attributes `attributesOfItem` reads without following it). No test writes one any more, so cfprefsd holds
    /// none of them and does not write them back.
    public static func deleteLeftovers(in directory: URL = userPreferences) {
        let files = FileManager.default
        for name in (try? files.contentsOfDirectory(atPath: directory.path)) ?? [] where isLeftover(name) {
            let file = directory.appending(path: name)
            guard let type = try? files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType,
                  type == .typeRegular else { continue }
            try? files.removeItem(at: file)
        }
    }

    /// Once per process: deletes the leftovers now and again when the process exits.
    public static func deleteLeftoversBeforeAndAfter() {
        let first = scheduled.withLock { scheduled in
            defer { scheduled = true }
            return !scheduled
        }
        guard first else { return }
        deleteLeftovers()
        atexit { TestPreferences.deleteLeftovers() }
    }
}
