import IOKit.pwr_mgt
import OSLog

/// Keeps the controller's display awake while a session runs, when the settings ask for it.
@MainActor public protocol DisplaySleepPrevention: AnyObject {
    func hold()
    func release()
}

@MainActor public final class SystemDisplaySleepPrevention: DisplaySleepPrevention {
    private var assertion: IOPMAssertionID?
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.controller", category: "power")

    public init() {}

    isolated deinit { release() }

    public func hold() {
        guard assertion == nil else { return }
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "远程桌面会话进行中" as CFString, &id
        )
        guard result == kIOReturnSuccess else {
            logger.error("Display sleep assertion failed result=\(result, privacy: .public)")
            return
        }
        assertion = id
    }

    public func release() {
        guard let assertion else { return }
        IOPMAssertionRelease(assertion)
        self.assertion = nil
    }
}
