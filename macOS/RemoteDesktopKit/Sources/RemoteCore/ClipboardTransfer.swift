import Foundation

@MainActor public protocol Clipboard: AnyObject {
    var changeCount: Int { get }
    func readContents(maximumBytes: Int, completion: @escaping @MainActor (ClipboardSnapshot) -> Void)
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

public enum ClipboardSnapshot: Sendable {
    case contents(ClipboardContents)
    case tooLarge
    case readFailed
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

    private struct ClipboardRead {
        let changeCount: Int
        let version: CopyVersion?
        var invalidated = false
    }

    private struct Incoming {
        let id: UUID
        let byteCount: Int
        let version: CopyVersion
        let changeCountAtStart: Int
        private var manifestBytesRemaining: Int
        private var manifest: ClipboardPayload.Manifest?
        private var bytes = Data()
        private var nextSequence: UInt64 = 0

        init(id: UUID, byteCount: Int, manifestByteCount: Int, version: CopyVersion, changeCountAtStart: Int) {
            self.id = id
            self.byteCount = byteCount
            self.version = version
            self.changeCountAtStart = changeCountAtStart
            manifestBytesRemaining = manifestByteCount
            if manifestByteCount > 0 { manifest = ClipboardPayload.Manifest(byteCount: byteCount) }
        }

        mutating func append(_ chunk: TransferChunk) -> Bool {
            guard UInt64(chunk.sequence) == nextSequence,
                  chunk.payload.count <= manifestBytesRemaining + byteCount - bytes.count else { return false }
            let manifestPart = chunk.payload.prefix(manifestBytesRemaining)
            if !manifestPart.isEmpty {
                guard manifest?.append(manifestPart) == true else { return false }
                manifestBytesRemaining -= manifestPart.count
                if manifestBytesRemaining == 0, manifest?.isComplete != true { return false }
            }
            bytes.append(chunk.payload.dropFirst(manifestPart.count))
            nextSequence += 1
            return true
        }

        func contents() -> ClipboardContents? {
            guard manifestBytesRemaining == 0, bytes.count == byteCount else { return nil }
            if let manifest { return manifest.contents(from: bytes) }
            return ClipboardPayload.decodePlainText(bytes)
        }
    }

    private struct Outgoing {
        let id = UUID()
        let payload: ClipboardPayload
        let revision: UInt64
        var started = false
        var offset = 0
        var nextSequence: UInt64 = 0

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
    private var clipboardRead: ClipboardRead?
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
        guard clipboardRead == nil else { return }
        let count = clipboard.changeCount
        guard count != changeCount else { return }
        changeCount = count
        pendingCopy = nil

        // Reserve the revision when the local copy is observed so a remote start cannot
        // change which copy wins just by arriving before a slow provider finishes.
        let version: CopyVersion?
        if highestRevision < .max {
            highestRevision += 1
            version = CopyVersion(revision: highestRevision, source: role)
        } else {
            version = nil
        }
        clipboardRead = ClipboardRead(changeCount: count, version: version)
        clipboard.readContents(maximumBytes: ClipboardPayload.maximumBytes) { [weak self] snapshot in
            self?.finishClipboardRead(snapshot)
        }
    }

    private func finishClipboardRead(_ snapshot: ClipboardSnapshot) {
        guard let read = clipboardRead else { return }
        clipboardRead = nil
        guard !read.invalidated, enabled, read.changeCount == clipboard.changeCount else { return }

        guard case let .contents(items) = snapshot else {
            if case .tooLarge = snapshot { reportOversize() }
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
        guard let version = read.version, let payload = ClipboardPayload(items: items, byteCount: byteCount) else { return }
        clipboardVersion = version
        pendingCopy = Outgoing(payload: payload, revision: version.revision)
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
        clipboardRead?.invalidated = true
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
                  let manifestByteCount = ClipboardPayload.manifestLength(of: message, byteCount: count),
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
            guard let contents = transfer.contents() else {
                reject(id)
                return
            }
            incoming = nil
            // A copy can arrive after the last poll while this transfer is in flight.
            captureClipboardChange()
            // Even an unsendable copy made after start must keep its local contents.
            let pendingVersion = clipboardRead.flatMap { $0.invalidated ? nil : $0.version }
            let localVersion = pendingVersion ?? clipboardVersion
            guard transfer.changeCountAtStart == clipboard.changeCount,
                  localVersion.map({ $0 < transfer.version }) ?? true else { return }
            guard let count = clipboard.writeContents(contents) else {
                _ = send(TransferControl(.error, id: id, reason: .clipboardWriteFailed))
                return
            }
            clipboardRead?.invalidated = true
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
        if incoming?.append(chunk) == false { reject(chunk.id) }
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
                let chunk = TransferChunk(id: transfer.id, sequence: UInt32(transfer.nextSequence),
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
