import Foundation
import ScreenCaptureKit

/// Reports a stream the system stopped, such as after screen recording was revoked.
final class StreamStopObserver: NSObject, SCStreamDelegate, Sendable {
    private let stopped: @Sendable (ObjectIdentifier, any Error) -> Void

    init(stopped: @escaping @Sendable (ObjectIdentifier, any Error) -> Void) {
        self.stopped = stopped
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let declined = (error as? SCStreamError)?.code == .userDeclined
        stopped(ObjectIdentifier(stream), declined ? DisplayCaptureError.screenRecordingDenied : error)
    }
}
