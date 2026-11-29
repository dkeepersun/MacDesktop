import Foundation
import Observation
import OSLog

@MainActor protocol HostLegacyAppFiles {
    func bundleIdentifier(at url: URL) -> String?
    func moveToTrash(_ url: URL) throws
}

@MainActor private struct SystemHostLegacyAppFiles: HostLegacyAppFiles {
    /// Reads Info.plist itself: `Bundle(url:)` caches bundles and keeps answering after the app is deleted.
    func bundleIdentifier(at url: URL) -> String? {
        let info = NSDictionary(contentsOf: url.appending(path: "Contents/Info.plist"))
        return info?["CFBundleIdentifier"] as? String
    }

    func moveToTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
}

/// The host was installed as Host.app before DKS-506 renamed it MacDesktop Host.app. Installing the new version
/// does not replace the old copy, which would leave two hosts with the same bundle ID in Applications.
@MainActor @Observable public final class HostLegacyApp {
    private static let url = URL(fileURLWithPath: "/Applications/Host.app")
    private static let bundleIdentifier = "com.dkeepersun.macdesktop.host"

    public let message = "「应用程序」里还有改名前的旧主机 Host.app，请移到废纸篓，免得装着两个主机。"
    public let buttonTitle = "移到废纸篓"
    public private(set) var isPresent = false
    public private(set) var failure: String?

    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "legacy-app")
    private let files: any HostLegacyAppFiles
    private let currentBundle: URL

    public convenience init() {
        self.init(files: SystemHostLegacyAppFiles(), currentBundle: Bundle.main.bundleURL)
    }

    init(files: any HostLegacyAppFiles, currentBundle: URL) {
        self.files = files
        self.currentBundle = currentBundle
        refresh()
    }

    public func refresh() {
        let present = currentBundle.standardizedFileURL.path != Self.url.path
            && files.bundleIdentifier(at: Self.url) == Self.bundleIdentifier
        if isPresent != present { isPresent = present }
        if !present, failure != nil { failure = nil }
    }

    public func moveToTrash() {
        do {
            try files.moveToTrash(Self.url)
            failure = nil
        } catch {
            logger.error("Cannot move the old Host.app to the Trash: \(error.localizedDescription)")
            failure = "没能移到废纸篓，请在访达里手动删除 Host.app。"
        }
        refresh()
    }
}
