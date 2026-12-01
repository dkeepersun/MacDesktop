import AppKit
import Foundation
import HostCore
import Sparkle

/// Sparkle behind `HostUpdater` (DKS-504). Info.plist turns on the scheduled checks and automatic downloads. This
/// adapter starts Sparkle, takes over when a downloaded update installs, keeps Sparkle's windows closed and passes
/// what Sparkle does on to `HostUpdates`.
@MainActor final class SparkleHostUpdater: NSObject, HostUpdater, SPUUpdaterDelegate,
    @preconcurrency SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?
    private weak var delegate: HostUpdates?

    func start(delegate: HostUpdates) {
        self.delegate = delegate
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self,
                                                      userDriverDelegate: self)
        self.controller = controller
        controller.startUpdater()
    }

    /// The owner asked (DKS-543): Sparkle's window shows what it finds, unlike the scheduled checks.
    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        delegate?.downloading(version: item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        delegate?.downloading(version: item.displayVersionString)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        delegate?.upToDate()
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        delegate?.failed(error.localizedDescription)
    }

    /// The host decides when the downloaded update installs: `immediateInstallHandler` installs it and relaunches
    /// the host. Sparkle still installs it if the host quits first.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        guard let delegate else { return false }
        // Sparkle asks on the main thread, and the host runs the handler there too.
        nonisolated(unsafe) let install = immediateInstallHandler
        delegate.readyToInstall(version: item.displayVersionString) { install() }
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        delegate?.installing()
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { true }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        if Self.isNoUpdate(error) {
            delegate?.upToDate()
        } else {
            delegate?.failed(error.localizedDescription)
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let failure = error.flatMap { Self.isNoUpdate($0) ? nil : $0.localizedDescription }
        delegate?.checkFinished(at: updater.lastUpdateCheckDate, error: failure)
    }

    /// Scheduled updates never show Sparkle's window: the menu's 「更新」 row shows them.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                             andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    /// Sparkle requires this once the delegate keeps a scheduled update hidden.
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {}

    private static func isNoUpdate(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue)
    }
}
