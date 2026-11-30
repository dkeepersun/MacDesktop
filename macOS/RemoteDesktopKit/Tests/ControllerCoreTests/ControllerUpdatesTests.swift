import ControllerCore
import Observation
import Testing

/// Stands in for Sparkle (DKS-503): records what the controller asked of it.
@MainActor private final class FakeUpdater: ControllerUpdater {
    private(set) var startCount = 0
    private(set) var checkCount = 0
    private(set) weak var delegate: ControllerUpdates?

    func start(delegate: ControllerUpdates) {
        startCount += 1
        self.delegate = delegate
    }

    func checkForUpdates() { checkCount += 1 }
}

/// Whether the controller is in a session, the way `ControllerSessionEngine.state.active` reports it.
@MainActor @Observable private final class FakeSession {
    var active = false
}

private let publicKey = "pfIShU4dEXqPd5ObYNfDBiQWcXozk7estwzTnF9BamQ="

@MainActor private func makeUpdates(publicKey key: String? = publicKey) -> (ControllerUpdates, FakeUpdater, FakeSession) {
    let updater = FakeUpdater()
    let session = FakeSession()
    let updates = ControllerUpdates(publicKey: key, updater: updater, inSession: { session.active })
    return (updates, updater, session)
}

/// Lets the main actor run the tasks a session change scheduled.
@MainActor private func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

@Test @MainActor func controllerWithAPublicKeyStartsTheUpdaterOnce() {
    let (updates, updater, _) = makeUpdates()

    updates.start()
    updates.start()

    #expect(updater.startCount == 1)
    #expect(updater.delegate === updates)
    #expect(updates.unavailableReason == nil)
}

@Test @MainActor func controllerWithoutAPublicKeyNeverStartsTheUpdaterAndCannotCheck() {
    for key in [nil, "", "  \n"] {
        let (updates, updater, _) = makeUpdates(publicKey: key)

        updates.start()
        updates.updaterCanCheck = true
        updates.checkForUpdates()

        #expect(updater.startCount == 0)
        #expect(updater.checkCount == 0)
        #expect(!updates.canCheckForUpdates)
        #expect(updates.unavailableReason == "这个版本没有配置更新")
    }
}

@Test @MainActor func checkForUpdatesFollowsWhetherSparkleCanCheckNow() {
    let (updates, updater, _) = makeUpdates()
    updates.start()

    #expect(!updates.canCheckForUpdates)
    updates.updaterCanCheck = true
    #expect(updates.canCheckForUpdates)
    updates.checkForUpdates()
    #expect(updater.checkCount == 1)

    // Sparkle is already checking.
    updates.updaterCanCheck = false
    updates.checkForUpdates()
    #expect(updater.checkCount == 1)
}

@Test @MainActor func checkingBeforeTheUpdaterStartedDoesNothing() {
    let (updates, updater, _) = makeUpdates()
    updates.updaterCanCheck = true

    updates.checkForUpdates()

    #expect(updater.checkCount == 0)
    #expect(!updates.canCheckForUpdates)
}

@Test @MainActor func relaunchWithoutASessionGoesAheadAtOnce() {
    let (updates, _, _) = makeUpdates()
    updates.start()
    var relaunched = 0

    #expect(!updates.postponesRelaunch { relaunched += 1 })
    #expect(relaunched == 0)
}

@Test @MainActor func relaunchDuringASessionWaitsUntilTheSessionEnds() async {
    let (updates, _, session) = makeUpdates()
    updates.start()
    session.active = true
    var relaunched = 0

    #expect(updates.postponesRelaunch { relaunched += 1 })
    await settle()
    #expect(relaunched == 0)

    session.active = false
    await settle()
    #expect(relaunched == 1)

    // A later session does not relaunch a second time.
    session.active = true
    session.active = false
    await settle()
    #expect(relaunched == 1)
}

@Test @MainActor func relaunchKeepsWaitingWhenTheNextSessionStartsBeforeItRuns() async {
    let (updates, _, session) = makeUpdates()
    updates.start()
    session.active = true
    var relaunched = 0
    #expect(updates.postponesRelaunch { relaunched += 1 })

    // Reconnecting to another host straight away: the controller never sat without a session.
    session.active = false
    session.active = true
    await settle()
    #expect(relaunched == 0)

    session.active = false
    await settle()
    #expect(relaunched == 1)
}

@Test @MainActor func quittingDuringAPostponedRelaunchLeavesTheUpdateForTheQuit() async {
    let (updates, _, session) = makeUpdates()
    updates.start()
    session.active = true
    var relaunched = 0
    #expect(updates.postponesRelaunch { relaunched += 1 })

    // Quitting ends the session itself (DKS-213); Sparkle installs the update as the controller quits.
    updates.prepareToTerminate()
    session.active = false
    await settle()

    #expect(relaunched == 0)
}

@Test @MainActor func relaunchAskedWhileQuittingNeverReopensTheController() async {
    let (updates, _, _) = makeUpdates()
    updates.start()
    var relaunched = 0
    updates.prepareToTerminate()

    // No session is left once quitting ended it, yet the user asked to quit, not to restart.
    #expect(updates.postponesRelaunch { relaunched += 1 })
    await settle()
    #expect(relaunched == 0)
}

@Test @MainActor func scheduledUpdateAlertWaitsWhileInASession() {
    let (updates, _, session) = makeUpdates()
    updates.start()

    #expect(updates.showsScheduledUpdate)
    session.active = true
    #expect(!updates.showsScheduledUpdate)
    session.active = false
    #expect(updates.showsScheduledUpdate)
}

