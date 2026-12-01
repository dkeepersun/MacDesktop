/// How far the setup window's numbered steps are (DKS-547): the line at the top, which steps are done, and which
/// step's button is the prominent one. Sharing the host is optional and not a step.
///
/// The host is ready once it is signed in, has its permissions, launches at login and is online. Automatic login
/// and the screen lock are recommended, not required (DKS-271): automatic login is impossible with FileVault on, so
/// they count as steps left but never keep the host from being ready.
public struct HostSetupProgress: Equatable, Sendable {
    public enum Step: CaseIterable, Sendable {
        case signIn, permissions, launchAtLogin, autoLogin, screenLock

        var isRequired: Bool { self != .autoLogin && self != .screenLock }
    }

    public let done: Set<Step>
    private let goServiceConnected: Bool

    /// Before signing in the window shows only the sign-in step and the host checks nothing, so no step is done:
    /// the count does not include steps that are not on screen yet.
    public init(
        signedIn: Bool, permissionsGranted: Bool, launchesAtLogin: Bool, logsInAutomatically: Bool,
        screenLockOff: Bool, goServiceConnected: Bool
    ) {
        let states: [(Step, Bool)] = [
            (.signIn, true), (.permissions, permissionsGranted), (.launchAtLogin, launchesAtLogin),
            (.autoLogin, logsInAutomatically), (.screenLock, screenLockOff),
        ]
        done = signedIn ? Set(states.filter(\.1).map(\.0)) : []
        self.goServiceConnected = goServiceConnected
    }

    public func isDone(_ step: Step) -> Bool { done.contains(step) }

    public var remaining: Int { Step.allCases.count - done.count }

    /// The first step not done: the one to do now.
    public var current: Step? { Step.allCases.first { !done.contains($0) } }

    private var requiredDone: Bool { Step.allCases.allSatisfy { !$0.isRequired || done.contains($0) } }

    public var isReady: Bool { requiredDone && goServiceConnected }

    public var headline: String {
        if isReady { return "主机已就绪" }
        return remaining > 0 ? "还差 \(remaining) 步" : "设置已完成"
    }

    /// Nothing before signing in: the sign-in step says the other steps come after it.
    public var note: String? {
        guard isDone(.signIn) else { return nil }
        let connect = "控制端登录同一账号即可连接。"
        if isReady {
            return remaining > 0 ? connect + "建议也做完剩下的 \(remaining) 步，免得 Mac mini 重启或锁屏后用不了。" : connect
        }
        return requiredDone ? "主机连上 Go 服务后，\(connect)" : "做完下面的步骤，控制端登录同一账号就能连接这台 Mac。"
    }
}
