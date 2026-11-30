import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RemoteCore
import UniformTypeIdentifiers

/// A JPEG of the main display the host took for the controllers' host cards (DKS-515).
public struct HostThumbnailImage: Equatable, Sendable {
    public let jpeg: Data
    public let width: Int
    public let height: Int

    public init(jpeg: Data, width: Int, height: Int) {
        self.jpeg = jpeg
        self.width = width
        self.height = height
    }
}

/// How the host takes its screen thumbnails, and where it keeps the setting 「向控制端显示屏幕缩略图」.
public struct HostThumbnailing {
    public var capture: @MainActor () async throws -> HostThumbnailImage
    public var sleep: @MainActor (Duration) async throws -> Void
    public var wallClock: @MainActor () -> Date
    public var defaults: UserDefaults?

    public init(
        capture: @escaping @MainActor () async throws -> HostThumbnailImage,
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        wallClock: @escaping @MainActor () -> Date = { Date() },
        defaults: UserDefaults? = .standard
    ) {
        self.capture = capture
        self.sleep = sleep
        self.wallClock = wallClock
        self.defaults = defaults
    }
}

/// Sends the host's screen thumbnail to the Go service (DKS-515): once it registers, every 60 seconds while it may
/// capture, and as soon as it may again after a session, a locked screen or missing permission kept it from it. A
/// picture the same as the last one sent is not sent again. Turning thumbnails off sends `cleared` and stops.
@MainActor final class HostThumbnailReporter {
    static let interval: Duration = .seconds(60)
    /// The Go service drops a host's thumbnails that come sooner than this after the last one it kept.
    static let spacing: Duration = .seconds(20)
    static let enabledKey = "showsScreenThumbnails"

    private let source: HostThumbnailing
    private let canCapture: @MainActor () -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private(set) var enabled: Bool
    private var connection: (any SignalingConnection)?
    /// The last picture sent on this connection, and when: the Go service keeps the latest only.
    private var lastDigest: SHA256.Digest?
    private var lastSentAt: ContinuousClock.Instant?
    /// A capture was skipped or is owed (a session just ended): take one as soon as the host may.
    private var due = false
    private var capturing = false
    private var timer: (fires: ContinuousClock.Instant, task: Task<Void, Never>)?
    private var lastSend: Task<Void, Never>?

    init(source: HostThumbnailing, canCapture: @escaping @MainActor () -> Bool,
         now: @escaping @MainActor () -> ContinuousClock.Instant) {
        self.source = source
        self.canCapture = canCapture
        self.now = now
        enabled = source.defaults?.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    /// The host registered on `connection`: a new Go service connection has no thumbnail of it yet.
    func start(on connection: any SignalingConnection) {
        self.connection = connection
        lastDigest = nil
        lastSentAt = nil
        lastSend = nil
        due = true
        schedule(at: now())
    }

    /// The connection ended; what is still queued for it goes nowhere else.
    func stop() {
        connection = nil
        cancelTimer()
        lastSend = nil
    }

    /// A session ended: the cards show the screen as it is now, not as before the session.
    func sessionEnded() {
        due = true
        conditionsChanged()
    }

    /// Whether the host may capture changed: take an owed capture now, if it may.
    func conditionsChanged() {
        guard due, enabled, connection != nil, !capturing, canCapture() else { return }
        let earliest = earliestSend
        if let timer, timer.fires <= earliest { return }
        schedule(at: earliest)
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        source.defaults?.set(enabled, forKey: Self.enabledKey)
        if enabled {
            due = true
            conditionsChanged()
            if timer == nil, connection != nil { schedule(at: earliestSend) }
        } else {
            cancelTimer()
            lastDigest = nil
            send(.cleared)
        }
    }

    private var earliestSend: ContinuousClock.Instant {
        max(now(), lastSentAt.map { $0 + Self.spacing } ?? now())
    }

    private func schedule(at instant: ContinuousClock.Instant) {
        cancelTimer()
        let delay = instant - now()
        let task = Task { [weak self, sleep = source.sleep] in
            if delay > .zero {
                do { try await sleep(delay) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await self?.tick()
        }
        timer = (instant, task)
    }

    private func cancelTimer() {
        timer?.task.cancel()
        timer = nil
    }

    private func tick() async {
        timer = nil
        guard enabled, let connection else { return }
        guard canCapture() else {
            due = true
            schedule(at: now() + Self.interval)
            return
        }
        if earliestSend > now() {
            due = true
            schedule(at: earliestSend)
            return
        }
        due = false
        capturing = true
        let image = try? await source.capture()
        capturing = false
        // The connection, the setting or a session may have changed while it captured.
        guard enabled, self.connection === connection, timer == nil else { return }
        guard canCapture() else {
            due = true
            schedule(at: now() + Self.interval)
            return
        }
        if let image {
            let digest = SHA256.hash(data: image.jpeg)
            if lastDigest != digest {
                lastDigest = digest
                lastSentAt = now()
                send(.image(HostThumbnail(jpeg: image.jpeg, capturedAt: source.wallClock(),
                                          width: image.width, height: image.height)))
            }
        }
        schedule(at: now() + Self.interval)
    }

    /// Each send waits for the one before on the same connection, so the Go service ends with the latest.
    private func send(_ update: HostThumbnailUpdate) {
        guard let connection else { return }
        let previous = lastSend
        lastSend = Task {
            await previous?.value
            try? await connection.send(SignalingMessage(.hostThumbnail(update)))
        }
    }
}

/// Scales and encodes the main display's screenshot for a host card.
enum HostThumbnailEncoder {
    static let width = 320
    static let maxBytes = 30 * 1024
    /// The Go service refuses taller pictures.
    static let maxHeight = 1024

    /// About 320 pixels wide, keeping the display's proportions.
    static func size(for display: CGSize) -> (width: Int, height: Int) {
        guard display.width > 0, display.height > 0 else { return (width, width * 10 / 16) }
        let height = Int((display.height * CGFloat(width) / display.width).rounded())
        return (width, min(max(height, 1), maxHeight))
    }

    /// A JPEG of about quality 0.6, lowered until it fits in `maxBytes`; nil when even the lowest does not.
    static func jpeg(_ image: CGImage) -> Data? {
        for quality in [0.6, 0.45, 0.3, 0.2] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if data.length <= maxBytes { return data as Data }
        }
        return nil
    }
}
