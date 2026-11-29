import Synchronization

/// Tracks recent encoded refinements until the controller reports a successful decode.
final class VideoRefinementReceipts: Sendable {
    private struct State {
        var enabled = false
        var nextID: UInt32 = 0
        var pending: [UInt32: @Sendable () -> Void] = [:]
    }

    private let state = Mutex(State())

    var isEnabled: Bool { state.withLock { $0.enabled } }

    func setEnabled(_ enabled: Bool) {
        state.withLock {
            $0.enabled = enabled
            if !enabled { $0.pending.removeAll() }
        }
    }

    func register(_ onDelivered: @escaping @Sendable () -> Void) -> UInt32? {
        state.withLock {
            guard $0.enabled else { return nil }
            let id = $0.nextID
            $0.nextID &+= 1
            $0.pending.removeValue(forKey: id &- UInt32(recentVideoFrameLimit))
            $0.pending[id] = onDelivered
            return id
        }
    }

    func acknowledge(_ id: UInt32) {
        let onDelivered = state.withLock { $0.pending.removeValue(forKey: id) }
        onDelivered?()
    }
}
