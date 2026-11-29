import CoreGraphics
import Foundation

/// Whether the Mac mini's screen is locked, and when that changes.
@MainActor public protocol HostScreenLock: AnyObject {
    var isLocked: Bool { get }
    var onChange: (@MainActor () -> Void)? { get set }
}

@MainActor public final class SystemHostScreenLock: HostScreenLock {
    public private(set) var isLocked: Bool
    public var onChange: (@MainActor () -> Void)?
    private var observers: [any NSObjectProtocol] = []

    public init() {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        isLocked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let center = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.update(locked: locked) }
            })
        }
    }

    private func update(locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        onChange?()
    }
}
