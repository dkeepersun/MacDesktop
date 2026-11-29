import Foundation
import ScreenCaptureKit

/// Reports a stream the system stopped, such as after screen recording was revoked.
final class StreamStopObserver: NSObject, SCStreamDelegate, Sendable {
    /// Keeps the stopped stream alive until it is compared with the current one, so a replacement stream
    /// allocated at the same address cannot be mistaken for it.
    struct StoppedStream: @unchecked Sendable {
        let stream: SCStream
    }

    private let stopped: @Sendable (StoppedStream, any Error) -> Void

    init(stopped: @escaping @Sendable (StoppedStream, any Error) -> Void) {
        self.stopped = stopped
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let declined = (error as? SCStreamError)?.code == .userDeclined
        stopped(StoppedStream(stream: stream), declined ? DisplayCaptureError.screenRecordingDenied : error)
    }
}
