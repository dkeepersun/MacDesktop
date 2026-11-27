import Foundation
import Synchronization

@MainActor public protocol Clipboard: AnyObject {
    var changeCount: Int { get }
    // An admitted write can defer observation until its system change count is known.
    var observedChange: ClipboardChange? { get }
    func readContents(at changeCount: Int, maximumBytes: Int, operation: ClipboardOperation,
                      completion: @escaping @MainActor (ClipboardSnapshot) -> Void)
    func writeContents(_ contents: ClipboardContents, at changeCount: Int, operation: ClipboardOperation,
                       completion: @escaping @MainActor (ClipboardWriteResult) -> Void)
}

public extension Clipboard {
    var observedChange: ClipboardChange? { ClipboardChange(count: changeCount) }
}

public struct ClipboardChange: Sendable {
    public let count: Int
    public let isRemoteWrite: Bool

    public init(count: Int, isRemoteWrite: Bool = false) {
        self.count = count
        self.isRemoteWrite = isRemoteWrite
    }
}

public final class ClipboardOperation: Sendable {
    private enum State { case pending, writing, cancelled }
    private let state = Mutex(State.pending)

    public var isCancelled: Bool { state.withLock { $0 == .cancelled } }

    // Once an adapter begins its system write, cancellation cannot interrupt that call.
    public func beginWrite() -> Bool {
        state.withLock {
            guard $0 == .pending else { return false }
            $0 = .writing
            return true
        }
    }

    package func cancel() {
        state.withLock {
            if $0 == .pending { $0 = .cancelled }
        }
    }
}

public enum ClipboardWriteResult: Sendable {
    case written(changeCount: Int)
    case changed
    case failed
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
    package enum Role: Sendable { case host, controller }

    private struct CopyVersion: Comparable, Sendable {
        let revision: UInt64
        let source: Role

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.revision != rhs.revision { return lhs.revision < rhs.revision }
            return lhs.source == .host && rhs.source == .controller
        }
    }

    private struct ClipboardRead {
        let operation = ClipboardOperation()
        let changeCount: Int
        let version: CopyVersion?
    }

    private struct ReceivedCopy: Sendable {
        let id: UUID
        let version: CopyVersion
        let localChangeAtStart: Int
        let contents: ClipboardContents
    }

    private struct ReceiveRetry {
        let id: UUID
        let localChangeAtStart: Int
        var requested = false
    }

    private struct Incoming: Sendable {
        let id: UUID
        let byteCount: Int
        let version: CopyVersion
        let localChangeAtStart: Int
        let manifestReader: ClipboardPayload.ManifestReader?
        private var manifestBytesRemaining: Int
        private var manifest: ClipboardPayload.Manifest?
        private var bytes = Data()
        private var nextSequence: UInt64 = 0

        init(id: UUID, byteCount: Int, manifestByteCount: Int, version: CopyVersion, localChangeAtStart: Int,
             onManifestProgress: @escaping @MainActor (UUID, UInt64) -> Void,
             onInvalidManifest: @escaping @MainActor (UUID) -> Void) {
            self.id = id
            self.byteCount = byteCount
            self.version = version
            self.localChangeAtStart = localChangeAtStart
            manifestBytesRemaining = manifestByteCount
            if manifestByteCount > ClipboardPayload.inlineBytes {
                manifestReader = ClipboardPayload.ManifestReader(byteCount: byteCount, onProgress: onManifestProgress,
                                                                 onInvalid: onInvalidManifest)
            } else {
                manifestReader = nil
                if manifestByteCount > 0 { manifest = ClipboardPayload.Manifest(byteCount: byteCount) }
            }
        }

        mutating func append(_ chunk: TransferChunk) -> Bool {
            guard UInt64(chunk.sequence) == nextSequence,
                  chunk.payload.count <= manifestBytesRemaining + byteCount - bytes.count else { return false }
            let manifestPart = chunk.payload.prefix(manifestBytesRemaining)
            if !manifestPart.isEmpty {
                manifestBytesRemaining -= manifestPart.count
                if let manifestReader {
                    guard manifestReader.append(manifestPart) else { return false }
                    if manifestBytesRemaining == 0 { manifestReader.finish() }
                } else {
                    guard manifest?.append(manifestPart) == true else { return false }
                    if manifestBytesRemaining == 0, manifest?.isComplete != true { return false }
                }
            }
            bytes.append(chunk.payload.dropFirst(manifestPart.count))
            nextSequence += 1
            return true
        }

        var isComplete: Bool { manifestBytesRemaining == 0 && bytes.count == byteCount }

        var needsAssemblyOffMain: Bool {
            manifestReader != nil || byteCount > ClipboardPayload.inlineBytes ||
                (manifest?.itemCount ?? 0) > ClipboardPayload.inlineItems
        }

        func assemble(decodedManifest: ClipboardPayload.Manifest? = nil) -> ReceivedCopy? {
            let contents = if let manifest = decodedManifest ?? manifest { manifest.contents(from: bytes) }
                else { ClipboardPayload.decodePlainText(bytes) }
            guard let contents else { return nil }
            return ReceivedCopy(id: id, version: version, localChangeAtStart: localChangeAtStart, contents: contents)
        }
    }

    private struct Outgoing {
        let id: UUID
        let payload: ClipboardPayload
        let revision: UInt64
        let changeCount: Int
        var started = false
        var offset = 0
        var nextSequence: UInt64 = 0
        var acknowledgedChunks: UInt64 = 0

        init(id: UUID = UUID(), payload: ClipboardPayload, revision: UInt64, changeCount: Int) {
            self.id = id
            self.payload = payload
            self.revision = revision
            self.changeCount = changeCount
        }

        func retry() -> Outgoing {
            Outgoing(id: id, payload: payload, revision: revision, changeCount: changeCount)
        }

        var awaitsManifestProgress: Bool {
            guard let count = payload.manifestByteCount, count > ClipboardPayload.inlineBytes, offset < count else {
                return false
            }
            return nextSequence - acknowledgedChunks >= ClipboardPayload.ManifestReader.chunkWindow
        }

        var start: TransferControl {
            TransferControl(.start, id: id, contentType: payload.manifestByteCount == nil ? ClipboardFormat.plainText.rawValue : nil,
                            byteCount: payload.byteCount, manifestByteCount: payload.manifestByteCount, revision: revision)
        }
    }

    private static let highWater: UInt64 = 512 * 1024
    private static let lowWater: UInt64 = 128 * 1024
    private static let pendingAssemblyLimit = 2

    private let clipboard: any Clipboard
    private let channel: any TransferChannel
    private let role: Role
    private let sleep: TransferSleep
    private let onEvent: ((ClipboardTransferEvent) -> Void)?
    private var preferred: Bool
    private var enabled = false
    private var changeCount = 0
    private var localChangeCount = 0
    private var clipboardReadEpoch = UUID()
    private var clipboardRead: ClipboardRead?
    private var clipboardWrite: ClipboardOperation?
    private var outgoingPreparation: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var pendingPolicy: TransferControl?
    private var pendingManifestAck: TransferControl?
    private var pendingOversizeNotices = 0
    private var expectedPolicyAck: UUID?
    private var firstPolicy = true
    private var incoming: Incoming?
    private var assembly: (token: UUID, task: Task<Void, Never>)?
    private var pendingAssemblies: [Incoming] = []
    private var receiveRetry: ReceiveRetry?
    private var receivedCopy: ReceivedCopy?
    private var outgoing: Outgoing?
    private var pendingCopy: Outgoing?
    private var lastSentCopy: Outgoing?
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

    deinit {
        poll?.cancel()
        clipboardRead?.operation.cancel()
        clipboardWrite?.cancel()
        outgoingPreparation?.cancel()
        incoming?.manifestReader?.cancel()
        pendingAssemblies.forEach { $0.manifestReader?.cancel() }
        assembly?.task.cancel()
    }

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

        flushManifestAck()
        if captureClipboardChange() { return }
        applyReceivedCopy()
        flushReceiveRetry()
        flushOutgoing(buffered: buffered)
    }

    private func flushOutgoing(buffered: UInt64) {
        flushOversizeNotice()
        flushContent(buffered: buffered)
    }

    @discardableResult
    private func captureClipboardChange() -> Bool {
        guard clipboardWrite == nil, let observation = clipboard.observedChange else { return false }
        let count = observation.count
        guard count != changeCount else { return false }
        if observation.isRemoteWrite {
            changeCount = count
            return false
        }
        cancelClipboardRead()
        discardPendingAssemblies()
        changeCount = count
        localChangeCount = count
        pendingCopy = nil
        lastSentCopy = nil

        // Reserve the revision when the local copy is observed so a remote start cannot
        // change which copy wins just by arriving before a slow provider finishes.
        let version: CopyVersion?
        if highestRevision < .max {
            highestRevision += 1
            version = CopyVersion(revision: highestRevision, source: role)
        } else {
            version = nil
        }
        let read = ClipboardRead(changeCount: count, version: version)
        clipboardRead = read
        clipboard.readContents(at: count, maximumBytes: ClipboardPayload.maximumBytes,
                               operation: read.operation) { [weak self, epoch = clipboardReadEpoch] snapshot in
            self?.finishClipboardRead(snapshot, operation: read.operation, epoch: epoch)
        }
        return true
    }

    private func cancelClipboardRead() {
        clipboardRead?.operation.cancel()
        clipboardRead = nil
        outgoingPreparation?.cancel()
        outgoingPreparation = nil
    }

    private func finishClipboardRead(_ snapshot: ClipboardSnapshot, operation: ClipboardOperation, epoch: UUID) {
        guard epoch == clipboardReadEpoch, enabled else { return }
        guard let read = clipboardRead, read.operation === operation else {
            // A confirmed size result can arrive after its copy has been superseded.
            if case .tooLarge = snapshot {
                reportOversize()
                flushOversizeNotice()
            }
            return
        }
        if case .tooLarge = snapshot {
            finishLocalCopy(.tooLarge, operation: operation)
            return
        }
        guard read.changeCount == clipboard.changeCount else {
            finishLocalCopy(.unavailable, operation: operation)
            return
        }
        if ClipboardPayload.needsPreparationOffMain(snapshot) {
            outgoingPreparation = Task.detached(priority: .userInitiated) { [weak self] in
                let preparation = ClipboardPayload.prepare(snapshot)
                guard !Task.isCancelled else { return }
                await self?.finishLocalCopy(preparation, operation: operation)
            }
        } else {
            finishLocalCopy(ClipboardPayload.prepare(snapshot), operation: operation)
        }
    }

    private func finishLocalCopy(_ preparation: ClipboardPayload.Preparation, operation: ClipboardOperation) {
        guard let read = clipboardRead, read.operation === operation else { return }
        clipboardRead = nil
        outgoingPreparation = nil
        guard enabled, let buffered = channel.bufferedAmount else { return }
        let copyIsCurrent = read.changeCount == clipboard.changeCount
        if case .tooLarge = preparation {
            reportOversize()
            if !copyIsCurrent { flushOversizeNotice() }
        }
        if copyIsCurrent {
            if case let .ready(payload) = preparation, let version = read.version {
                clipboardVersion = version
                pendingCopy = Outgoing(payload: payload, revision: version.revision, changeCount: read.changeCount)
            }
        } else if captureClipboardChange() {
            return
        }
        applyReceivedCopy()
        flushOutgoing(buffered: buffered)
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
        localChangeCount = changeCount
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
        if outgoing != nil || pendingCopy != nil || pendingPolicy != nil ||
            pendingManifestAck != nil || pendingOversizeNotices > 0 {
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
        clipboardReadEpoch = UUID()
        cancelClipboardRead()
        clipboardWrite?.cancel()
        clipboardWrite = nil
        incoming?.manifestReader?.cancel()
        incoming = nil
        assembly?.task.cancel()
        assembly = nil
        discardPendingAssemblies()
        receiveRetry = nil
        receivedCopy = nil
        outgoing = nil
        pendingCopy = nil
        lastSentCopy = nil
        pendingManifestAck = nil
        pendingOversizeNotices = 0
        backpressured = false
        highestRevision = 0
        clipboardVersion = nil
        localChangeCount = changeCount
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

    private func recordManifestProgress(_ chunks: UInt64, for id: UUID, reader: UUID) {
        guard incoming?.manifestReader?.id == reader else { return }
        pendingManifestAck = TransferControl(.ack, id: id, acknowledgedChunks: chunks)
        flushManifestAck()
    }

    private func flushManifestAck() {
        guard let acknowledgment = pendingManifestAck, send(acknowledgment) else { return }
        pendingManifestAck = nil
    }

    private func flushReceiveRetry() {
        guard let retry = receiveRetry, !retry.requested, pendingAssemblies.count < Self.pendingAssemblyLimit else {
            return
        }
        guard retry.localChangeAtStart == localChangeCount else {
            receiveRetry = nil
            return
        }
        if send(TransferControl(.error, id: retry.id, reason: .clipboardRetry)) {
            receiveRetry?.requested = true
        }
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
            if let chunks = message.acknowledgedChunks {
                guard let transfer = outgoing, transfer.id == id,
                      chunks > transfer.acknowledgedChunks, chunks <= transfer.nextSequence else { return }
                outgoing?.acknowledgedChunks = chunks
                checkClipboard()
                return
            }
            if lastSentCopy?.id == id {
                lastSentCopy = nil
                return
            }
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
            let localChangeAtStart = if let retry = receiveRetry, retry.id == id { retry.localChangeAtStart }
                else { localChangeCount }
            receiveRetry = nil
            // An ordered start for a new ID supersedes a transfer whose end never arrived.
            incoming?.manifestReader?.cancel()
            pendingManifestAck = nil
            incoming = Incoming(id: id, byteCount: count, manifestByteCount: manifestByteCount,
                                version: CopyVersion(revision: revision, source: source),
                                localChangeAtStart: localChangeAtStart,
                                onManifestProgress: { [weak self] reader, chunks in
                                    self?.recordManifestProgress(chunks, for: id, reader: reader)
                                }, onInvalidManifest: { [weak self] reader in
                                    guard let self, incoming?.manifestReader?.id == reader else { return }
                                    reject(id)
                                })
        case .end:
            guard let transfer = incoming, transfer.id == id else { return }
            guard transfer.isComplete else {
                reject(id)
                return
            }
            incoming = nil
            pendingManifestAck = nil
            if transfer.needsAssemblyOffMain {
                if assembly == nil {
                    assembleLargeCopy(transfer)
                } else if pendingAssemblies.count < Self.pendingAssemblyLimit {
                    pendingAssemblies.append(transfer)
                } else {
                    // Leave the snapshot with its sender until there is room to receive it.
                    transfer.manifestReader?.cancel()
                    receiveRetry = ReceiveRetry(id: id, localChangeAtStart: transfer.localChangeAtStart)
                }
            } else {
                finishReceivedCopy(transfer.assemble(), id: id)
            }
        case .cancel:
            if incoming?.id == id {
                incoming?.manifestReader?.cancel()
                incoming = nil
                pendingManifestAck = nil
            }
        case .error:
            switch message.reason {
            case .clipboardTooLarge:
                if role == .controller { onEvent?(.clipboardTooLarge) }
            case .clipboardRetry:
                guard let copy = lastSentCopy, copy.id == id else { return }
                lastSentCopy = nil
                guard copy.changeCount == clipboard.changeCount else { return }
                pendingCopy = copy.retry()
                checkClipboard()
            default:
                if outgoing?.id == id { outgoing = nil }
                if lastSentCopy?.id == id { lastSentCopy = nil }
            }
        }
    }

    private func assembleLargeCopy(_ transfer: Incoming) {
        let token = UUID()
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let copy: ReceivedCopy?
            if let reader = transfer.manifestReader {
                let manifest = await withTaskCancellationHandler {
                    await reader.result.value
                } onCancel: {
                    reader.cancel()
                }
                copy = manifest.flatMap { transfer.assemble(decodedManifest: $0) }
            } else {
                copy = transfer.assemble()
            }
            guard !Task.isCancelled else { return }
            await self?.finishAssembly(copy, id: transfer.id, token: token)
        }
        assembly = (token, task)
    }

    private func finishAssembly(_ copy: ReceivedCopy?, id: UUID, token: UUID) {
        guard assembly?.token == token else { return }
        finishReceivedCopy(copy, id: id)
        guard assembly?.token == token else { return }
        assembly = nil
        if let next = pendingAssemblies.popLast() {
            assembleLargeCopy(next)
        }
        flushReceiveRetry()
    }

    private func discardPendingAssemblies() {
        pendingAssemblies.forEach { $0.manifestReader?.cancel() }
        pendingAssemblies.removeAll()
    }

    private func finishReceivedCopy(_ copy: ReceivedCopy?, id: UUID) {
        guard let copy else {
            _ = send(TransferControl(.error, id: id, reason: .invalidContent))
            return
        }
        // Observe copies made after the last poll before deciding which version wins.
        captureClipboardChange()
        guard copy.localChangeAtStart == localChangeCount,
              receivedCopy.map({ $0.version < copy.version }) ?? true else { return }
        // Keep earlier completed copies as fallbacks until a newer copy passes validation.
        pendingAssemblies.removeAll { pending in
            guard pending.localChangeAtStart == copy.localChangeAtStart, pending.version <= copy.version else {
                return false
            }
            pending.manifestReader?.cancel()
            return true
        }
        receivedCopy = copy
        applyReceivedCopy()
    }

    private func applyReceivedCopy() {
        guard clipboardWrite == nil, let copy = receivedCopy, clipboard.observedChange?.count == changeCount else { return }
        // Wait on the provider only if a sendable local result could win.
        if let readVersion = clipboardRead?.version, copy.version < readVersion { return }
        receivedCopy = nil
        // Even an unsendable local copy made during the transfer keeps its contents.
        guard copy.localChangeAtStart == localChangeCount,
              clipboardVersion.map({ $0 < copy.version }) ?? true else { return }
        let operation = ClipboardOperation()
        clipboardWrite = operation
        clipboard.writeContents(copy.contents, at: changeCount, operation: operation) { [weak self] result in
            self?.finishClipboardWrite(result, id: copy.id, version: copy.version, operation: operation)
        }
    }

    private func finishClipboardWrite(
        _ result: ClipboardWriteResult, id: UUID, version: CopyVersion, operation: ClipboardOperation
    ) {
        guard clipboardWrite === operation else { return }
        clipboardWrite = nil
        switch result {
        case let .written(count):
            cancelClipboardRead()
            pendingCopy = nil
            lastSentCopy = nil
            changeCount = count
            clipboardVersion = version
            _ = send(TransferControl(.ack, id: id))
        case .changed:
            captureClipboardChange()
        case .failed:
            _ = send(TransferControl(.error, id: id, reason: .clipboardWriteFailed))
        }
        applyReceivedCopy()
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
        incoming?.manifestReader?.cancel()
        incoming = nil
        pendingManifestAck = nil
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
                guard !transfer.awaitsManifestProgress else { return }
                let bytes = transfer.payload.bytes
                let end = min(transfer.offset + TransferChunk.maximumPayloadSize, bytes.count)
                let range = (bytes.startIndex + transfer.offset)..<(bytes.startIndex + end)
                let chunk = TransferChunk(id: transfer.id, sequence: UInt32(transfer.nextSequence),
                                          payload: bytes.subdata(in: range))
                guard channel.sendTransfer(chunk.encode(), isBinary: true) else { return }
                transfer.offset = end
                transfer.nextSequence += 1
            } else {
                if send(TransferControl(.end, id: transfer.id)) {
                    if transfer.changeCount == changeCount { lastSentCopy = transfer }
                    outgoing = nil
                }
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
