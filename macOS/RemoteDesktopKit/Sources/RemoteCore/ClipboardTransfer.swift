import Foundation
import Synchronization

@MainActor public protocol Clipboard: AnyObject {
    func observeChange(operation: ClipboardOperation, completion: @escaping @MainActor (ClipboardChange?) -> Void)
    func readContents(at changeCount: Int, maximumBytes: Int, operation: ClipboardOperation,
                      completion: @escaping @MainActor (ClipboardSnapshot) -> Void)
    func writeContents(_ contents: ClipboardContents, at changeCount: Int, operation: ClipboardOperation,
                       completion: @escaping @MainActor (ClipboardWriteResult) -> Void)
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
    private enum State { case pending, admitted, committing, cancelled }
    private let state = Mutex(State.pending)

    public var isCancelled: Bool { state.withLock { $0 == .cancelled } }

    // Ordinary file cancellation defers to an admitted clipboard write.
    public func beginWrite() -> Bool {
        state.withLock {
            guard $0 == .pending else { return false }
            $0 = .admitted
            return true
        }
    }

    // Claim immediately before publication, then make the system calls outside the lock.
    public func claimWriteCommit() -> Bool {
        state.withLock {
            guard $0 == .admitted else { return false }
            $0 = .committing
            return true
        }
    }

    @discardableResult package func cancel(respectingAdmission: Bool = true) -> Bool {
        state.withLock {
            guard $0 != .committing, !respectingAdmission || $0 != .admitted else { return false }
            $0 = .cancelled
            return true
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
    case fileURL = "public.file-url"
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
    case tooManyItems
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
    case clipboardTooManyItems
    case failure(TransferControl.Failure)
    case file(FileTransferEvent)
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

@MainActor final class TransferSender {
    private static let highWater: UInt64 = 512 * 1024
    private static let lowWater: UInt64 = 128 * 1024

    private let channel: any TransferChannel
    private var backpressured = false

    init(channel: any TransferChannel) { self.channel = channel }

    var hasCapacity: Bool {
        guard let buffered = channel.bufferedAmount else { return false }
        if buffered >= Self.highWater { backpressured = true }
        guard !backpressured || buffered <= Self.lowWater else { return false }
        backpressured = false
        return true
    }

    func reset() { backpressured = false }

    func send(_ control: TransferControl, bypassingBackpressure: Bool = false) -> Bool {
        guard bypassingBackpressure || hasCapacity, let data = try? JSONEncoder().encode(control) else { return false }
        return channel.sendTransfer(data, isBinary: false)
    }

    func sendChunk(_ data: Data) -> Bool {
        hasCapacity && channel.sendTransfer(data, isBinary: true)
    }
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
        var isFile = false
    }

    private struct Incoming {
        let id: UUID
        let byteCount: Int
        let version: CopyVersion
        let localChangeAtStart: Int
        private var manifestBytesRemaining: Int
        private var manifestData = Data()
        private var manifest: ClipboardPayload.Manifest?
        private var bytes = Data()
        private var nextSequence: UInt64 = 0

        init(id: UUID, byteCount: Int, manifestByteCount: Int, version: CopyVersion, localChangeAtStart: Int) {
            self.id = id
            self.byteCount = byteCount
            self.version = version
            self.localChangeAtStart = localChangeAtStart
            manifestBytesRemaining = manifestByteCount
        }

        mutating func append(_ chunk: TransferChunk) -> Bool {
            guard UInt64(chunk.sequence) == nextSequence,
                  chunk.payload.count <= manifestBytesRemaining + byteCount - bytes.count else { return false }
            let manifestPart = chunk.payload.prefix(manifestBytesRemaining)
            if !manifestPart.isEmpty {
                manifestData.append(manifestPart)
                manifestBytesRemaining -= manifestPart.count
                if manifestBytesRemaining == 0 {
                    guard let parsed = ClipboardPayload.Manifest(manifestData, byteCount: byteCount) else { return false }
                    manifest = parsed
                    manifestData = Data()
                }
            }
            bytes.append(chunk.payload.dropFirst(manifestPart.count))
            nextSequence += 1
            return true
        }

        func assemble() -> ReceivedCopy? {
            guard manifestBytesRemaining == 0, bytes.count == byteCount else { return nil }
            let contents = if let manifest { manifest.contents(from: bytes) } else { ClipboardPayload.decodePlainText(bytes) }
            guard let contents else { return nil }
            return ReceivedCopy(id: id, version: version, localChangeAtStart: localChangeAtStart, contents: contents)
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

    private let clipboard: any Clipboard
    private let channel: any TransferChannel
    private let sender: TransferSender
    private let role: Role
    private let sleep: TransferSleep
    private let onEvent: ((ClipboardTransferEvent) -> Void)?
    private var preferred: Bool
    private var enabled = false
    private var changeCount: Int?
    private var localCopyGeneration = 0
    private var clipboardObservation: ClipboardOperation?
    private var clipboardRead: ClipboardRead?
    private var clipboardWrite: (operation: ClipboardOperation, fileID: UUID?)?
    private var outgoingPreparation: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var pendingPolicy: TransferControl?
    private var pendingClipboardAck: UUID?
    private var pendingErrors: [TransferControl] = []
    private var expectedPolicyAck: UUID?
    private var firstPolicy = true
    private var incoming: Incoming?
    private var receivedCopy: ReceivedCopy?
    private var outgoing: Outgoing?
    private var pendingCopy: Outgoing?
    private var highestRevision: UInt64 = 0
    private var clipboardVersion: CopyVersion?
    private var files: FileTransfer?
    private var fileTransferCountAtChannelClose: Int?
    private var incomingFileCopy: (id: UUID, version: CopyVersion, localChangeAtStart: Int)?

    package init(
        clipboard: any Clipboard, channel: any TransferChannel, role: Role,
        enabled: Bool = true, sleep: @escaping TransferSleep, files configuration: FileTransferConfiguration? = nil,
        fileNow: @escaping () -> ContinuousClock.Instant = { .now },
        onEvent: ((ClipboardTransferEvent) -> Void)? = nil
    ) {
        self.clipboard = clipboard
        self.channel = channel
        let sender = TransferSender(channel: channel)
        self.sender = sender
        self.role = role
        self.sleep = sleep
        self.onEvent = onEvent
        preferred = enabled
        if let configuration {
            files = FileTransfer(sender: sender, configuration: configuration, now: fileNow) { [weak self] id, revision in
                self?.recordFileStart(id: id, revision: revision)
            } onFiles: { [weak self] id, urls in
                self?.finishReceivedFiles(id: id, urls: urls)
            } onDiscard: { [weak self] id, respectingClipboardCommit in
                self?.discardReceivedFiles(id: id, respectingClipboardCommit: respectingClipboardCommit) ?? true
            } onRejectedStart: { [weak self] id, reason in
                self?.queueError(reason, id: id, kind: .fileError)
            } onEvent: { event in
                onEvent?(.file(event))
            }
        }
        channel.onTransfer = { [weak self] event in self?.handle(event) }
        if channel.bufferedAmount != nil { start() }
    }

    deinit {
        poll?.cancel()
        clipboardObservation?.cancel()
        clipboardRead?.operation.cancel()
        clipboardWrite?.operation.cancel()
        outgoingPreparation?.cancel()
    }

    package func close() {
        stop()
        channel.onTransfer = nil
    }

    package func setEnabled(_ value: Bool) {
        guard role == .controller, value != preferred else { return }
        preferred = value
        guard poll != nil else { return }
        resetClipboardContent()
        pendingPolicy = nil
        resetClipboardBaseline()
        sendPreference()
    }

    package func cancelFileTransfer(_ id: UUID) {
        files?.cancel(id: id)
    }

    package var unfinishedFileTransferCount: Int {
        fileTransferCountAtChannelClose ?? files?.unfinishedTransferCount ?? 0
    }

    package var canSendFileDrop: Bool {
        role == .controller && files != nil && poll != nil && channel.bufferedAmount != nil
    }

    package func sendFileDrop(_ urls: [URL]) -> Bool {
        guard canSendFileDrop, !urls.isEmpty, urls.allSatisfy(\.isFileURL), let files else { return false }
        files.startSelection(urls, delivery: .finder)
        return true
    }

    package func checkClipboard() {
        guard poll != nil, channel.bufferedAmount != nil else { return }
        flushPolicy()
        files?.flush()
        flushErrors()
        guard enabled || changeCount == nil else { return }
        if enabled {
            flushClipboardAck()
        }

        if !observeClipboard(), enabled { flushContent() }
    }

    @discardableResult
    private func observeClipboard() -> Bool {
        guard clipboardObservation == nil, clipboardRead == nil, clipboardWrite == nil else { return false }
        let operation = ClipboardOperation()
        clipboardObservation = operation
        clipboard.observeChange(operation: operation) { [weak self] observation in
            guard let self, clipboardObservation === operation else { return }
            clipboardObservation = nil
            if changeCount == nil, let observation {
                changeCount = observation.count
                flushPolicy()
            }
            guard enabled, channel.bufferedAmount != nil else { return }
            if let observation {
                if captureClipboardChange(observation) { return }
                applyReceivedCopy(at: observation.count)
            }
            flushContent()
        }
        return true
    }

    private func resetClipboardBaseline() {
        clipboardObservation?.cancel()
        clipboardObservation = nil
        changeCount = nil
        observeClipboard()
    }

    private func captureClipboardChange(_ observation: ClipboardChange) -> Bool {
        let count = observation.count
        guard count != changeCount else { return false }
        if observation.isRemoteWrite {
            changeCount = count
            return false
        }
        changeCount = count
        localCopyGeneration += 1
        pendingCopy = nil
        files?.discardUnstartedClipboardSelection()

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
                               operation: read.operation) { [weak self] snapshot in
            self?.finishClipboardRead(snapshot, operation: read.operation)
        }
        return true
    }

    private func finishClipboardRead(_ snapshot: ClipboardSnapshot, operation: ClipboardOperation) {
        guard clipboardRead?.operation === operation else { return }
        if case .tooLarge = snapshot {
            finishLocalCopy(.tooLarge, operation: operation)
            return
        }
        if case .tooManyItems = snapshot {
            finishLocalCopy(.tooManyItems, operation: operation)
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
        guard clipboardRead?.operation === operation else { return }
        clipboard.observeChange(operation: operation) { [weak self] observation in
            self?.publishLocalCopy(preparation, operation: operation, observation: observation)
        }
    }

    private func publishLocalCopy(
        _ preparation: ClipboardPayload.Preparation, operation: ClipboardOperation, observation: ClipboardChange?
    ) {
        guard let read = clipboardRead, read.operation === operation else { return }
        clipboardRead = nil
        outgoingPreparation = nil
        guard enabled, channel.bufferedAmount != nil else { return }
        let copyIsCurrent = read.changeCount == observation?.count
        switch preparation {
        case .tooLarge: reportLimit(.clipboardTooLarge)
        case .tooManyItems: reportLimit(.clipboardTooManyItems)
        case let .ready(payload) where copyIsCurrent:
            if let version = read.version {
                clipboardVersion = version
                pendingCopy = Outgoing(payload: payload, revision: version.revision)
            }
        case let .files(urls) where copyIsCurrent:
            if let version = read.version, let files {
                clipboardVersion = version
                files.startSelection(urls, delivery: .clipboard(version.revision))
            }
        case .invalidContent where copyIsCurrent:
            reportFailure(.invalidContent, id: UUID())
        case .ready, .files, .invalidContent, .unavailable: break
        }
        if !copyIsCurrent, let observation, captureClipboardChange(observation) {
            return
        }
        if let observation { applyReceivedCopy(at: observation.count) }
        flushContent()
    }

    private func reportLimit(_ reason: TransferControl.Failure) {
        if role == .host {
            queueError(reason, id: UUID())
        } else {
            onEvent?(reason == .clipboardTooLarge ? .clipboardTooLarge : .clipboardTooManyItems)
        }
    }

    private func handle(_ event: TransferChannelEvent) {
        switch event {
        case .opened: start()
        case .closed:
            // The transfer channel can close before the peer reports a failed path.
            if poll != nil { fileTransferCountAtChannelClose = files?.unfinishedTransferCount }
            stop()
        case let .message(data, isBinary):
            guard poll != nil, channel.bufferedAmount != nil else { return }
            if isBinary {
                receiveChunk(data)
            } else if data.count <= TransferChunk.maximumPacketSize, !data.contains(0),
                      String(data: data, encoding: .utf8) != nil,
                      let control = try? JSONDecoder().decode(TransferControl.self, from: data) {
                receiveControl(control)
            }
        }
    }

    private func start() {
        guard poll == nil, channel.bufferedAmount != nil else { return }
        fileTransferCountAtChannelClose = nil
        resetClipboardBaseline()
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
        if files?.needsPolling == true || outgoing != nil || pendingCopy != nil ||
            pendingPolicy != nil || pendingClipboardAck != nil || !pendingErrors.isEmpty {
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
        clipboardObservation?.cancel()
        clipboardObservation = nil
        files?.stop()
        resetClipboardContent()
        pendingErrors.removeAll()
        sender.reset()
        onEvent?(.statusChanged(.unavailable))
    }

    private func resetClipboardContent() {
        enabled = false
        files?.resetClipboardTransfers(awaitingPolicyAck: role == .controller)
        incomingFileCopy = nil
        clipboardRead?.operation.cancel()
        clipboardRead = nil
        outgoingPreparation?.cancel()
        outgoingPreparation = nil
        clipboardWrite?.operation.cancel()
        clipboardWrite = nil
        incoming = nil
        receivedCopy = nil
        outgoing = nil
        pendingCopy = nil
        pendingClipboardAck = nil
        pendingErrors.removeAll { !$0.type.isFileControl }
        highestRevision = 0
        clipboardVersion = nil
        localCopyGeneration = 0
    }

    private func sendPreference() {
        let id = UUID()
        expectedPolicyAck = id
        pendingPolicy = TransferControl(.clipboardSync, id: id, enabled: preferred)
        onEvent?(.statusChanged(.awaitingHost))
        flushPolicy()
    }

    private func flushPolicy() {
        // An enable request or acknowledgement promises a usable clipboard baseline.
        // Send the policy on the ordered channel even when content is paused.
        guard let policy = pendingPolicy, !preferred || changeCount != nil,
              sender.send(policy, bypassingBackpressure: true) else { return }
        pendingPolicy = nil
        if role == .host {
            enabled = preferred
            onEvent?(.statusChanged(enabled ? .enabled : .disabled))
        }
    }

    private func queueError(_ reason: TransferControl.Failure, id: UUID, kind: TransferControl.Kind = .error) {
        if pendingErrors.count == 32 {
            let replaced = pendingErrors.firstIndex { $0.reason == reason } ?? pendingErrors.startIndex
            pendingErrors.remove(at: replaced)
        }
        pendingErrors.append(TransferControl(kind, id: id, reason: reason))
        flushErrors()
    }

    private func flushErrors() {
        for _ in 0..<4 {
            guard let error = pendingErrors.first, sender.send(error) else { return }
            pendingErrors.removeFirst()
        }
    }

    private func flushClipboardAck() {
        guard let id = pendingClipboardAck, sender.send(TransferControl(.ack, id: id)) else { return }
        pendingClipboardAck = nil
    }

    private func receiveControl(_ message: TransferControl) {
        guard enabled || message.type.isFileControl || message.type == .clipboardSync || message.type == .ack else { return }
        let id = message.transferID
        switch message.type {
        case .fileStart:
            if message.destination == .finder {
                guard role == .host else { return }
            } else {
                guard enabled else { return }
            }
            if let files {
                files.receiveStart(message)
            } else {
                reportFailure(.fileTransferFailed, id: id, kind: .fileError)
            }
        case .fileProgress:
            files?.receiveCredit(message)
        case .fileEnd:
            files?.receiveEnd(id: id)
        case .fileAck:
            files?.receiveAck(id: id)
        case .fileCancel:
            files?.receiveTermination(id: id, failure: nil)
        case .fileError:
            files?.receiveTermination(id: id, failure: message.reason ?? .fileTransferFailed)
        case .clipboardSync:
            guard role == .host, let value = message.enabled else { return }
            let needsBaseline = !firstPolicy || !value
            firstPolicy = false
            preferred = value
            resetClipboardContent()
            // The ordered acknowledgement follows any content queued under the previous setting.
            pendingPolicy = TransferControl(.ack, id: id)
            if needsBaseline { resetClipboardBaseline() }
            checkClipboard()
        case .ack:
            guard role == .controller, id == expectedPolicyAck else { return }
            expectedPolicyAck = nil
            files?.clipboardPolicyAcknowledged()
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
                reportFailure(.invalidContent, id: id)
                return
            }
            highestRevision = max(highestRevision, revision)
            let source: Role = role == .controller ? .host : .controller
            // An ordered start for a new ID supersedes a transfer whose end never arrived.
            incoming = Incoming(id: id, byteCount: count, manifestByteCount: manifestByteCount,
                                version: CopyVersion(revision: revision, source: source),
                                localChangeAtStart: localCopyGeneration)
        case .end:
            guard let transfer = incoming, transfer.id == id else { return }
            guard let copy = transfer.assemble() else {
                reject(id)
                return
            }
            incoming = nil
            finishReceivedCopy(copy)
        case .cancel:
            if incoming?.id == id { incoming = nil }
        case .error:
            switch message.reason {
            case .clipboardTooLarge:
                if role == .controller { onEvent?(.clipboardTooLarge) }
            case .clipboardTooManyItems:
                if role == .controller { onEvent?(.clipboardTooManyItems) }
            case .invalidContent, .clipboardWriteFailed, .fileTransferFailed:
                if outgoing?.id == id { outgoing = nil }
                if let reason = message.reason { onEvent?(.failure(reason)) }
            case .sourceChanged, nil: break
            }
        }
    }

    private func recordFileStart(id: UUID, revision: UInt64) {
        highestRevision = max(highestRevision, revision)
        let source: Role = role == .controller ? .host : .controller
        incomingFileCopy = (id, CopyVersion(revision: revision, source: source), localCopyGeneration)
    }

    private func finishReceivedFiles(id: UUID, urls: [URL]) {
        guard let copy = incomingFileCopy, copy.id == id else { return }
        incomingFileCopy = nil
        let contents = urls.map { [ClipboardRepresentation(.fileURL, Data($0.absoluteString.utf8))] }
        finishReceivedCopy(ReceivedCopy(id: id, version: copy.version, localChangeAtStart: copy.localChangeAtStart,
                                        contents: contents, isFile: true))
    }

    private func discardReceivedFiles(id: UUID, respectingClipboardCommit: Bool) -> Bool {
        if let write = clipboardWrite, write.fileID == id {
            let cancelled = write.operation.cancel(respectingAdmission: respectingClipboardCommit)
            guard cancelled || !respectingClipboardCommit else { return false }
            clipboardWrite = nil
        }
        if incomingFileCopy?.id == id { incomingFileCopy = nil }
        if receivedCopy?.id == id, receivedCopy?.isFile == true { receivedCopy = nil }
        return true
    }

    private func finishReceivedCopy(_ copy: ReceivedCopy) {
        guard copy.localChangeAtStart == localCopyGeneration,
              receivedCopy.map({ $0.version < copy.version }) ?? true else {
            if copy.isFile { files?.finishClipboardDelivery(id: copy.id, result: .changed) }
            return
        }
        let superseded = receivedCopy
        receivedCopy = copy
        if let superseded, superseded.isFile {
            files?.finishClipboardDelivery(id: superseded.id, result: .changed)
        }
        // Check for local copies made after the last poll before delivery.
        observeClipboard()
    }

    private func applyReceivedCopy(at observedCount: Int) {
        guard clipboardRead == nil, clipboardWrite == nil, let copy = receivedCopy,
              observedCount == changeCount, copy.isFile || pendingClipboardAck == nil else { return }
        receivedCopy = nil
        // Even an unsendable local copy made during the transfer keeps its contents.
        guard copy.localChangeAtStart == localCopyGeneration,
              clipboardVersion.map({ $0 < copy.version }) ?? true else {
            if copy.isFile { files?.finishClipboardDelivery(id: copy.id, result: .changed) }
            return
        }
        let operation = ClipboardOperation()
        clipboardWrite = (operation, copy.isFile ? copy.id : nil)
        clipboard.writeContents(copy.contents, at: observedCount, operation: operation) { [weak self] result in
            self?.finishClipboardWrite(result, copy: copy, operation: operation)
        }
    }

    private func finishClipboardWrite(
        _ result: ClipboardWriteResult, copy: ReceivedCopy, operation: ClipboardOperation
    ) {
        guard clipboardWrite?.operation === operation else { return }
        clipboardWrite = nil
        switch result {
        case let .written(count):
            pendingCopy = nil
            changeCount = count
            clipboardVersion = copy.version
            if copy.isFile {
                files?.finishClipboardDelivery(id: copy.id, result: result)
            } else {
                pendingClipboardAck = copy.id
                flushClipboardAck()
            }
        case .changed:
            if copy.isFile { files?.finishClipboardDelivery(id: copy.id, result: result) }
            observeClipboard()
            return
        case .failed:
            if copy.isFile {
                files?.finishClipboardDelivery(id: copy.id, result: result)
            } else {
                reportFailure(.clipboardWriteFailed, id: copy.id)
            }
        }
        if receivedCopy != nil { observeClipboard() }
    }

    private func receiveChunk(_ data: Data) {
        guard let chunk = TransferChunk(packet: data) else {
            guard let (kind, id) = TransferChunk.identity(in: data) else { return }
            switch kind {
            case .file: files?.rejectMalformedChunk(id: id)
            case .clipboard: if enabled, incoming?.id == id { reject(id) }
            }
            return
        }
        switch chunk.kind {
        case .file: files?.receive(chunk)
        case .clipboard:
            guard enabled, incoming?.id == chunk.id else { return }
            if incoming?.append(chunk) == false { reject(chunk.id) }
        }
    }

    private func reject(_ id: UUID) {
        incoming = nil
        reportFailure(.invalidContent, id: id)
    }

    private func reportFailure(_ reason: TransferControl.Failure, id: UUID, kind: TransferControl.Kind = .error) {
        queueError(reason, id: id, kind: kind)
        onEvent?(.failure(reason))
    }

    private func flushContent() {
        if outgoing == nil {
            outgoing = pendingCopy
            pendingCopy = nil
        }
        guard var transfer = outgoing else { return }

        // Bound work per main-actor turn so input callbacks can run while a large copy is queued.
        for _ in 0..<4 {
            guard sender.hasCapacity else { return }
            if !transfer.started {
                guard sender.send(transfer.start) else { return }
                transfer.started = true
            } else if transfer.offset < transfer.payload.bytes.count {
                let bytes = transfer.payload.bytes
                let end = min(transfer.offset + TransferChunk.maximumPayloadSize, bytes.count)
                let range = (bytes.startIndex + transfer.offset)..<(bytes.startIndex + end)
                let chunk = TransferChunk(id: transfer.id, sequence: UInt32(transfer.nextSequence),
                                          payload: bytes.subdata(in: range))
                guard sender.sendChunk(chunk.encode()) else { return }
                transfer.offset = end
                transfer.nextSequence += 1
            } else {
                if sender.send(TransferControl(.end, id: transfer.id)) { outgoing = nil }
                return
            }
            outgoing = transfer
        }
    }
}
