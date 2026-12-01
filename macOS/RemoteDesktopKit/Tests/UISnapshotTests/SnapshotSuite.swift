import Foundation
import Testing
import TestSupport

/// Sets up the test process for a suite of snapshots: Chinese formats, and no test preferences left behind (see
/// `TestPreferences`).
struct SnapshotSuite: SuiteTrait, TestScoping {
    let isRecursive = false

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        Self.useChineseFormats()
        TestPreferences.deleteLeftoversBeforeAndAfter()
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
