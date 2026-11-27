import Foundation

@MainActor public protocol Clipboard: AnyObject {
    var changeCount: Int { get }
    func readContents() -> [ClipboardFormat: Data]
    func writeContents(_ contents: [ClipboardFormat: Data]) -> Int?
}

public enum ClipboardFormat: String, CaseIterable, Codable, Sendable {
    case plainText = "text/plain"
    case rtf = "text/rtf"
    case html = "text/html"
    case png = "image/png"
    case tiff = "image/tiff"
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
        let representations: [TransferControl.Representation]
        let version: CopyVersion
        let changeCountAtStart: Int
        var nextSequence: UInt32 = 0
        var bytes = Data()

        func contents() -> [ClipboardFormat: Data]? {
            guard bytes.count == byteCount else { return nil }
            var result: [ClipboardFormat: Data] = [:]
            var offset = 0
            for representation in representations {
                let end = offset + representation.byteCount
                let data = bytes.subdata(in: offset..<end)
                if representation.format == .plainText, String(data: data, encoding: .utf8) == nil { return nil }
                result[representation.format] = data
                offset = end
            }
            return result
        }
    }

    private struct Outgoing {
        let id = UUID()
        let bytes: Data
        let representations: [TransferControl.Representation]
        let revision: UInt64
        var started = false
        var offset = 0
        var nextSequence: UInt32 = 0

        var start: TransferControl {
            if representations.count == 1, representations[0].format == .plainText {
                return TransferControl(.start, id: id, contentType: ClipboardFormat.plainText.rawValue,
                                       byteCount: bytes.count, revision: revision)
            }
            return TransferControl(.start, id: id, representations: representations,
                                   byteCount: bytes.count, revision: revision)
        }
    }

    private static let maximumClipboardBytes = 20 * 1024 * 1024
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
    private var pendingOversizeNotice: TransferControl?
    private var expectedPolicyAck: UUID?
    private var firstPolicy = true
    private var incoming: Incoming?
    private var outgoing: Outgoing?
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
        guard outgoing == nil, pendingOversizeNotice == nil, count != changeCount else { return }
        let contents = clipboard.readContents()
        guard count == clipboard.changeCount else { return }
        changeCount = count
        guard !contents.isEmpty else { return }

        var byteCount = 0
        var representations: [TransferControl.Representation] = []
        for format in ClipboardFormat.allCases {
            guard let data = contents[format] else { continue }
            guard data.count <= Self.maximumClipboardBytes - byteCount else {
                if role == .host {
                    pendingOversizeNotice = TransferControl(.error, id: UUID(), reason: .clipboardTooLarge)
                } else {
                    onEvent?(.clipboardTooLarge)
                }
                return
            }
            byteCount += data.count
            representations.append(.init(format: format, byteCount: data.count))
        }
        guard highestRevision < .max else { return }
        var bytes = Data()
        bytes.reserveCapacity(byteCount)
        for representation in representations {
            if let data = contents[representation.format] { bytes.append(data) }
        }
        highestRevision += 1
        clipboardVersion = CopyVersion(revision: highestRevision, source: role)
        outgoing = Outgoing(bytes: bytes, representations: representations, revision: highestRevision)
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
        outgoing == nil && pendingPolicy == nil && pendingOversizeNotice == nil ? .milliseconds(100) : .milliseconds(20)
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
        pendingOversizeNotice = nil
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
        guard let error = pendingOversizeNotice, let buffered = channel.bufferedAmount,
              buffered < Self.highWater, send(error) else { return }
        pendingOversizeNotice = nil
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
            guard let count = message.byteCount, (0...Self.maximumClipboardBytes).contains(count),
                  let representations = Self.clipboardRepresentations(in: message, byteCount: count),
                  let revision = message.revision, revision > 0 else {
                _ = send(TransferControl(.error, id: id, reason: .invalidContent))
                return
            }
            highestRevision = max(highestRevision, revision)
            let source: Role = role == .controller ? .host : .controller
            // An ordered start for a new ID supersedes a transfer whose end never arrived.
            incoming = Incoming(id: id, byteCount: count, representations: representations,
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

    private static func clipboardRepresentations(
        in message: TransferControl, byteCount: Int
    ) -> [TransferControl.Representation]? {
        guard let representations = message.representations else {
            guard message.contentType == ClipboardFormat.plainText.rawValue else { return nil }
            return [.init(format: .plainText, byteCount: byteCount)]
        }
        guard message.contentType == nil, !representations.isEmpty else { return nil }
        var formats: Set<ClipboardFormat> = []
        var remaining = byteCount
        for representation in representations {
            guard formats.insert(representation.format).inserted,
                  (0...remaining).contains(representation.byteCount) else { return nil }
            remaining -= representation.byteCount
        }
        return remaining == 0 ? representations : nil
    }

    private func receiveChunk(_ data: Data) {
        guard let chunk = TransferChunk(packet: data) else {
            if let id = incoming?.id { reject(id) }
            return
        }
        guard incoming?.id == chunk.id else { return }
        guard chunk.sequence == incoming?.nextSequence,
              let remaining = incoming.map({ $0.byteCount - $0.bytes.count }),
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
            } else if transfer.offset < transfer.bytes.count {
                let end = min(transfer.offset + TransferChunk.maximumPayloadSize, transfer.bytes.count)
                let chunk = TransferChunk(id: transfer.id, sequence: transfer.nextSequence,
                                          payload: transfer.bytes.subdata(in: transfer.offset..<end))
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
