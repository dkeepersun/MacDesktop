import Foundation

@MainActor public protocol Clipboard: AnyObject {
    var changeCount: Int { get }
    func readContents(maximumBytes: Int) -> ClipboardSnapshot
    func writeContents(_ contents: ClipboardContents) -> Int?
}

public enum ClipboardFormat: String, CaseIterable, Codable, Sendable {
    case plainText = "text/plain"
    case rtf = "text/rtf"
    case html = "text/html"
    case png = "image/png"
    case tiff = "image/tiff"
}

public struct ClipboardRepresentation: Equatable, Sendable {
    public let format: ClipboardFormat
    public let data: Data

    public init(_ format: ClipboardFormat, _ data: Data) {
        self.format = format
        self.data = data
    }
}

public typealias ClipboardContents = [[ClipboardRepresentation]]

public enum ClipboardSnapshot {
    case contents(ClipboardContents)
    case tooLarge
}

public typealias TransferSleep = @MainActor (Duration) async throws -> Void

public enum ClipboardSyncStatus: Equatable {
    case unavailable
    case awaitingHost
    case enabled
    case disabled
}

package enum ClipboardTransferEvent {
    case statusChanged(ClipboardSyncStatus)
    case clipboardTooLarge
}

public enum TransferChannelEvent: Sendable {
    case opened
    case message(Data, isBinary: Bool)
    case closed
}

@MainActor public protocol TransferChannel: AnyObject {
    var onTransfer: ((TransferChannelEvent) -> Void)? { get set }
    var bufferedAmount: UInt64? { get }
    func sendTransfer(_ data: Data, isBinary: Bool) -> Bool
}

@MainActor package final class ClipboardTransfer {
    package enum Role { case host, controller }

    private struct CopyVersion: Comparable {
        let revision: UInt64
        let source: Role

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.revision != rhs.revision { return lhs.revision < rhs.revision }
            return lhs.source == .host && rhs.source == .controller
        }
    }

    private struct Incoming {
        let id: UUID
        let byteCount: Int
        let manifestByteCount: Int
        let version: CopyVersion
        let changeCountAtStart: Int
        var nextSequence: UInt32 = 0
        var bytes = Data()

        var wireByteCount: Int { byteCount + manifestByteCount }
    }

    private struct Outgoing {
        let id = UUID()
        let payload: ClipboardPayload
        let revision: UInt64
        var started = false
        var offset = 0
        var nextSequence: UInt32 = 0

        var start: TransferControl {
            TransferControl(.start, id: id, contentType: payload.manifestByteCount == nil ? ClipboardFormat.plainText.rawValue : nil,
                            byteCount: payload.byteCount, manifestByteCount: payload.manifestByteCount, revision: revision)
        }
    }

    private static let highWater: UInt64 = 512 * 1024
    private static let lowWater: UInt64 = 128 * 1024

    private let clipboard: any Clipboard
    private let channel: any TransferChannel
    private let role: Role
    private let sleep: TransferSleep
    private let onEvent: ((ClipboardTransferEvent) -> Void)?
    private var preferred: Bool
    private var enabled = false
    private var changeCount = 0
    private var poll: Task<Void, Never>?
    private var pendingPolicy: TransferControl?
    private var pendingOversizeNotices = 0
    private var expectedPolicyAck: UUID?
    private var firstPolicy = true
    private var incoming: Incoming?
    private var outgoing: Outgoing?
    private var pendingCopy: Outgoing?
    private var highestRevision: UInt64 = 0
    private var clipboardVersion: CopyVersion?
    private var backpressured = false

    package init(
        clipboard: any Clipboard, channel: any TransferChannel, role: Role,
        enabled: Bool = true, sleep: @escaping TransferSleep, onEvent: ((ClipboardTransferEvent) -> Void)? = nil
    ) {
        self.clipboard = clipboard
        self.channel = channel
        self.role = role
        self.sleep = sleep
        self.onEvent = onEvent
        preferred = enabled
        channel.onTransfer = { [weak self] event in self?.handle(event) }
        if channel.bufferedAmount != nil { start() }
    }

    deinit { poll?.cancel() }

    package func close() {
        stop()
        channel.onTransfer = nil
    }

    package func setEnabled(_ value: Bool) {
        guard role == .controller, value != preferred else { return }
        preferred = value
        guard poll != nil else { return }
        changeCount = clipboard.changeCount
        resetContent()
        sendPreference()
    }

    package func checkClipboard() {
        guard poll != nil, let buffered = channel.bufferedAmount else { return }
        flushPolicy()
        guard enabled else { return }

        captureClipboardChange()
        flushOversizeNotice()
        flushContent(buffered: buffered)
    }

    private func captureClipboardChange() {
        let count = clipboard.changeCount
        guard count != changeCount else { return }
        let snapshot = clipboard.readContents(maximumBytes: ClipboardPayload.maximumBytes)
        guard count == clipboard.changeCount else { return }
        changeCount = count
        pendingCopy = nil
        guard case let .contents(items) = snapshot else {
            reportOversize()
            return
        }
        guard !items.isEmpty else { return }

        var byteCount = 0
        for representation in items.joined() {
            guard representation.data.count <= ClipboardPayload.maximumBytes - byteCount else {
                reportOversize()
                return
            }
            byteCount += representation.data.count
        }
        guard highestRevision < .max, let payload = ClipboardPayload(items: items, byteCount: byteCount) else { return }
        highestRevision += 1
        clipboardVersion = CopyVersion(revision: highestRevision, source: role)
        pendingCopy = Outgoing(payload: payload, revision: highestRevision)
    }

    private func reportOversize() {
        if role == .host {
            pendingOversizeNotices += 1
        } else {
            onEvent?(.clipboardTooLarge)
        }
    }

    private func handle(_ event: TransferChannelEvent) {
        switch event {
        case .opened: start()
        case .closed: stop()
        case let .message(data, isBinary):
            guard poll != nil, channel.bufferedAmount != nil else { return }
            if isBinary {
                if enabled { receiveChunk(data) }
            } else if data.count <= TransferChunk.maximumPacketSize,
                      let control = try? JSONDecoder().decode(TransferControl.self, from: data) {
                receiveControl(control)
            }
        }
    }

    private func start() {
        guard poll == nil, channel.bufferedAmount != nil else { return }
        changeCount = clipboard.changeCount
        poll = Task { [weak self, sleep] in
            while !Task.isCancelled, let delay = self?.pollDelay {
                do { try await sleep(delay) }
                catch { return }
                guard !Task.isCancelled else { return }
                self?.checkClipboard()
            }
        }
        if role == .controller { sendPreference() }
    }

    private var pollDelay: Duration {
        if outgoing != nil || pendingCopy != nil || pendingPolicy != nil || pendingOversizeNotices > 0 {
            return .milliseconds(20)
        }
        return .milliseconds(100)
    }

    private func stop() {
        poll?.cancel()
        poll = nil
        expectedPolicyAck = nil
        pendingPolicy = nil
        firstPolicy = true
        resetContent()
        onEvent?(.statusChanged(.unavailable))
    }

    private func resetContent() {
        enabled = false
        incoming = nil
        outgoing = nil
        pendingCopy = nil
        pendingOversizeNotices = 0
        backpressured = false
        highestRevision = 0
        clipboardVersion = nil
    }

    private func sendPreference() {
        let id = UUID()
        expectedPolicyAck = id
        pendingPolicy = TransferControl(.clipboardSync, id: id, enabled: preferred)
        onEvent?(.statusChanged(.awaitingHost))
        flushPolicy()
    }

    private func flushPolicy() {
        guard let policy = pendingPolicy, send(policy) else { return }
        pendingPolicy = nil
        if role == .host { enabled = preferred }
    }

    private func flushOversizeNotice() {
        guard pendingOversizeNotices > 0, let buffered = channel.bufferedAmount, buffered < Self.highWater,
              send(TransferControl(.error, id: UUID(), reason: .clipboardTooLarge)) else { return }
        pendingOversizeNotices -= 1
    }

    private func receiveControl(_ message: TransferControl) {
        guard enabled || message.type == .clipboardSync || message.type == .ack else { return }
        let id = message.transferID
        switch message.type {
        case .clipboardSync:
            guard role == .host, let value = message.enabled else { return }
            if !firstPolicy || !value { changeCount = clipboard.changeCount }
            firstPolicy = false
            preferred = value
            resetContent()
            // The ordered acknowledgement follows any content queued under the previous setting.
            pendingPolicy = TransferControl(.ack, id: id)
            checkClipboard()
        case .ack:
            guard role == .controller, id == expectedPolicyAck else { return }
            expectedPolicyAck = nil
            enabled = preferred
            onEvent?(.statusChanged(enabled ? .enabled : .disabled))
            checkClipboard()
        case .start:
            if incoming?.id == id {
                reject(id)
                return
            }
            guard let count = message.byteCount, (0...ClipboardPayload.maximumBytes).contains(count),
                  let manifestByteCount = ClipboardPayload.manifestLength(of: message),
                  let revision = message.revision, revision > 0 else {
                _ = send(TransferControl(.error, id: id, reason: .invalidContent))
                return
            }
            highestRevision = max(highestRevision, revision)
            let source: Role = role == .controller ? .host : .controller
            // An ordered start for a new ID supersedes a transfer whose end never arrived.
            incoming = Incoming(id: id, byteCount: count, manifestByteCount: manifestByteCount,
                                version: CopyVersion(revision: revision, source: source),
                                changeCountAtStart: changeCount)
        case .end:
            guard let transfer = incoming, transfer.id == id else { return }
            guard transfer.bytes.count == transfer.wireByteCount,
                  let contents = ClipboardPayload.decode(transfer.bytes, manifestByteCount: transfer.manifestByteCount) else {
                reject(id)
                return
            }
            incoming = nil
            // A copy can arrive after the last poll while this transfer is in flight.
            captureClipboardChange()
            // Copies too large to send still change the clipboard without creating a new revision.
            guard transfer.changeCountAtStart == clipboard.changeCount,
                  clipboardVersion.map({ $0 < transfer.version }) ?? true else { return }
            guard let count = clipboard.writeContents(contents) else {
                _ = send(TransferControl(.error, id: id, reason: .clipboardWriteFailed))
                return
            }
            changeCount = count
            clipboardVersion = transfer.version
            _ = send(TransferControl(.ack, id: id))
        case .cancel:
            if incoming?.id == id { incoming = nil }
        case .error:
            if message.reason == .clipboardTooLarge {
                if role == .controller { onEvent?(.clipboardTooLarge) }
            } else if outgoing?.id == id {
                outgoing = nil
            }
        }
    }

    private func receiveChunk(_ data: Data) {
        guard let chunk = TransferChunk(packet: data) else {
            if let id = incoming?.id { reject(id) }
            return
        }
        guard incoming?.id == chunk.id else { return }
        guard chunk.sequence == incoming?.nextSequence,
              let remaining = incoming.map({ $0.wireByteCount - $0.bytes.count }),
              chunk.payload.count <= remaining else {
            reject(chunk.id)
            return
        }
        incoming?.bytes.append(chunk.payload)
        incoming?.nextSequence += 1
    }

    private func reject(_ id: UUID) {
        incoming = nil
        _ = send(TransferControl(.error, id: id, reason: .invalidContent))
    }

    private func flushContent(buffered: UInt64) {
        if outgoing == nil {
            outgoing = pendingCopy
            pendingCopy = nil
        }
        guard var transfer = outgoing else { return }
        if backpressured, buffered > Self.lowWater { return }
        backpressured = false

        // Bound work per main-actor turn so input callbacks can run while a large copy is queued.
        for _ in 0..<4 {
            guard let buffered = channel.bufferedAmount else { return }
            if buffered >= Self.highWater {
                backpressured = true
                return
            }

            if !transfer.started {
                guard send(transfer.start) else { return }
                transfer.started = true
            } else if transfer.offset < transfer.payload.bytes.count {
                let bytes = transfer.payload.bytes
                let end = min(transfer.offset + TransferChunk.maximumPayloadSize, bytes.count)
                let range = (bytes.startIndex + transfer.offset)..<(bytes.startIndex + end)
                let chunk = TransferChunk(id: transfer.id, sequence: transfer.nextSequence,
                                          payload: bytes.subdata(in: range))
                guard channel.sendTransfer(chunk.encode(), isBinary: true) else { return }
                transfer.offset = end
                transfer.nextSequence += 1
            } else {
                if send(TransferControl(.end, id: transfer.id)) { outgoing = nil }
                return
            }
            outgoing = transfer
        }
    }

    private func send(_ control: TransferControl) -> Bool {
        guard let data = try? JSONEncoder().encode(control) else { return false }
        return channel.sendTransfer(data, isBinary: false)
    }
}
