import Foundation
import IOKit.pwr_mgt
import OSLog

@MainActor public protocol HostPowerManagement: AnyObject {
    func preventSystemSleep()
    func allowSystemSleep()
    func declareUserActivity()
    func preventDisplaySleep()
    func allowDisplaySleep()
}

@MainActor public final class SystemHostPowerManagement: HostPowerManagement {
    private let logger = Logger(subsystem: "com.dkeepersun.macdesktop.host", category: "power")
    private var systemAssertion: IOPMAssertionID?
    private var displayAssertion: IOPMAssertionID?
    private var userActivityAssertion: IOPMAssertionID?

    public init() {}

    deinit {
        let assertions = [displayAssertion, userActivityAssertion, systemAssertion]
        for assertion in assertions { releaseAssertion(assertion) }
    }

    public func preventSystemSleep() {
        guard systemAssertion == nil else { return }
        systemAssertion = createAssertion("PreventUserIdleSystemSleep", name: "Mac Desktop 主机运行中")
    }

    public func allowSystemSleep() {
        releaseAssertion(systemAssertion)
        systemAssertion = nil
    }

    public func declareUserActivity() {
        var id = userActivityAssertion ?? IOPMAssertionID(kIOPMNullAssertionID)
        let result = IOPMAssertionDeclareUserActivity("Mac Desktop 主机会话开始" as CFString, kIOPMUserActiveRemote, &id)
        if result == kIOReturnSuccess {
            userActivityAssertion = id
        } else {
            logger.error("Cannot declare user activity: \(result)")
        }
    }

    public func preventDisplaySleep() {
        guard displayAssertion == nil else { return }
        displayAssertion = createAssertion("PreventUserIdleDisplaySleep", name: "Mac Desktop 主机会话进行中")
    }

    public func allowDisplaySleep() {
        releaseAssertion(displayAssertion)
        displayAssertion = nil
        releaseAssertion(userActivityAssertion)
        userActivityAssertion = nil
    }

    private func createAssertion(_ type: String, name: String) -> IOPMAssertionID? {
        var id = IOPMAssertionID(kIOPMNullAssertionID)
        let result = IOPMAssertionCreateWithName(
            type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id
        )
        guard result == kIOReturnSuccess else {
            logger.error("Cannot create \(type, privacy: .public) assertion: \(result)")
            return nil
        }
        return id
    }

    private nonisolated func releaseAssertion(_ id: IOPMAssertionID?) {
        guard let id else { return }
        let result = IOPMAssertionRelease(id)
        // The user activity assertion can expire on its own.
        if result != kIOReturnSuccess, result != kIOReturnNotFound {
            logger.error("Cannot release power assertion: \(result)")
        }
    }
}
