import ControllerCore
import Foundation
import Sparkle

/// Sparkle behind `ControllerUpdater` (DKS-503). Info.plist turns on the scheduled checks and automatic
/// downloads, so a downloaded update installs as the controller quits. This adapter starts Sparkle, opens its
/// standard window on「检查更新…」and passes Sparkle's questions on to `ControllerUpdates`.
@MainActor final class SparkleControllerUpdater: NSObject, ControllerUpdater, SPUUpdaterDelegate,
    @preconcurrency SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?
    private weak var delegate: ControllerUpdates?
    private var canCheckObservation: NSKeyValueObservation?

    func start(delegate: ControllerUpdates) {
        self.delegate = delegate
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self,
                                                      userDriverDelegate: self)
        self.controller = controller
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) {
            [weak self] updater, _ in
            MainActor.assumeIsolated { self?.delegate?.updaterCanCheck = updater.canCheckForUpdates }
        }
        controller.startUpdater()
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        delegate?.postponesRelaunch(until: installHandler) ?? false
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                             andInImmediateFocus immediateFocus: Bool) -> Bool {
        delegate?.showsScheduledUpdate ?? true
    }

    /// Sparkle requires this once the delegate keeps a scheduled update hidden. Nothing else is shown: the update
    /// installs as the controller quits.
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {}
}
