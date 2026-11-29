import AppKit
import Foundation
import Observation
import OSLog

@MainActor protocol HostLegacyAppSystem {
    func bundleIdentifier(at url: URL) -> String?
    func isRunning(at url: URL) -> Bool
    /// Asks the copy running from `url` to quit normally. False when it refuses.
    func quit(at url: URL) -> Bool
    func moveToTrash(_ url: URL) throws
}

@MainActor private struct SystemHostLegacyApp: HostLegacyAppSystem {
    /// Reads Info.plist itself: `Bundle(url:)` caches bundles and keeps answering after the app is deleted.
    func bundleIdentifier(at url: URL) -> String? {
        let info = NSDictionary(contentsOf: url.appending(path: "Contents/Info.plist"))
        return info?["CFBundleIdentifier"] as? String
    }

    func isRunning(at url: URL) -> Bool { !runningApplications(at: url).isEmpty }

    func quit(at url: URL) -> Bool {
        let applications = runningApplications(at: url)
        return !applications.isEmpty && applications.allSatisfy { $0.terminate() }
    }

    func moveToTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    private func runningApplications(at url: URL) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == url.path
        }
    }
}

/// The host was installed as Host.app before DKS-506 renamed it MacDesktop Host.app. Installing the new version
/// does not replace the old copy, which would leave two hosts with the same bundle ID and installation ID.
@MainActor @Observable public final class HostLegacyApp {
    private static let bundleIdentifier = "com.dkeepersun.macdesktop.host"
    private static let trashMessage = "「应用程序」里还有改名前的旧主机 Host.app，请移到废纸篓，免得装着两个主机。"
    private static let runningMessage = "旧版主机 Host.app 正在运行，先退出它，再移到废纸篓。"

    public private(set) var isPresent = false
    public private(set) var isRunning = false
    public private(set) var failure: String?
    public var message: String { isRunning ? Self.runningMessage : Self.trashMessage }
    public var buttonTitle: String { isRunning ? "退出旧版主机" : "移到废纸篓" }

    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "legacy-app")
    private let system: any HostLegacyAppSystem
    private let currentPath: String
    private let candidates: [URL]
    private var copies: [URL] = []
    @ObservationIgnored private var trashesAfterQuit = false

    public convenience init() {
        self.init(system: SystemHostLegacyApp(), currentBundle: Bundle.main.bundleURL,
                  homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
    }

    init(system: any HostLegacyAppSystem, currentBundle: URL, homeDirectory: URL) {
        self.system = system
        currentPath = currentBundle.standardizedFileURL.path
        candidates = [URL(fileURLWithPath: "/Applications/Host.app"),
                      homeDirectory.appending(path: "Applications/Host.app")]
        refresh()
    }

    public func refresh() {
        copies = candidates.filter {
            $0.path != currentPath && system.bundleIdentifier(at: $0) == Self.bundleIdentifier
        }
        let running = copies.contains(where: system.isRunning)
        if isPresent != !copies.isEmpty { isPresent = !copies.isEmpty }
        if isRunning != running {
            isRunning = running
            failure = nil
        }
        if !isPresent, failure != nil { failure = nil }
        if trashesAfterQuit, !running {
            trashesAfterQuit = false
            if isPresent { moveToTrash() }
        }
    }

    /// Quits the running old copy first; it is moved to the Trash once it has quit.
    public func perform() {
        refresh()
        if isRunning { quit() } else { moveToTrash() }
    }

    private func quit() {
        let accepted = copies.filter(system.isRunning).allSatisfy(system.quit)
        if accepted {
            trashesAfterQuit = true
        } else {
            logger.error("The old Host.app did not accept the request to quit")
            failure = "旧版主机没有退出，请在它的菜单栏面板里点「退出主机」。"
        }
    }

    private func moveToTrash() {
        do {
            for copy in copies { try system.moveToTrash(copy) }
            failure = nil
        } catch {
            logger.error("Cannot move the old Host.app to the Trash: \(error.localizedDescription)")
            failure = "没能移到废纸篓，请在访达里手动删除 Host.app。"
        }
        refresh()
    }
}
