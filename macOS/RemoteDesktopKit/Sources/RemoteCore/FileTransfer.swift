import Foundation

public struct FileTransferProgress: Equatable, Identifiable {
    public let id: UUID
    public let receiving: Bool
    public let fileName: String
    public let transferredBytes: Int
    public let totalBytes: Int
    public let remainingSeconds: Int?
}

package enum FileTransferEvent {
    case progress(FileTransferProgress)
    case completed(UUID)
    case cancelled(UUID)
    case failed(UUID, TransferControl.Failure)
    case skippedLinks(Int)
}

@MainActor package final class FileTransferCleanup {
    private var pending: [UUID: Task<Void, Never>] = [:]

    package init() {}

    func discard(_ writer: FileTransferWriter) {
        let id = UUID()
        pending[id] = Task {
            await writer.discard()
            pending[id] = nil
        }
    }

    package func waitForCompletion() async {
        while let task = pending.values.first {
            await task.value
        }
    }
}

@MainActor final class FileTransfer {
    // The sender waits for the disk acknowledgement after every window.
    private static let window = 32
    private static let framesPerTurn = 4
    private static let pendingTerminalLimit = 32
    private static let peerReplyTimeout: Duration = .seconds(60)

    private final class Progress {
        let id: UUID
        let receiving: Bool
        let total: Int
        let startedAt: ContinuousClock.Instant
        var name: String
        var reportedBytes = 0

        init(id: UUID, receiving: Bool, name: String, total: Int, startedAt: ContinuousClock.Instant) {
            self.id = id
            self.receiving = receiving
            self.name = name
            self.total = total
            self.startedAt = startedAt
        }

        func snapshot(at now: ContinuousClock.Instant) -> FileTransferProgress {
            let duration = startedAt.duration(to: now).components
            let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            let estimate = seconds * Double(total - reportedBytes) / Double(reportedBytes)
            let remaining = estimate.isFinite && estimate < Double(Int.max) && estimate >= 0 ? Int(estimate.rounded(.up)) : nil
            return FileTransferProgress(id: id, receiving: receiving, fileName: name,
                                        transferredBytes: reportedBytes, totalBytes: total, remainingSeconds: remaining)
        }
    }

    private final class Outgoing {
        let progress: Progress
        let revision: UInt64
        let manifestBytes: Int
        let reader: FileTransferReader
        var started = false
        var sentEnd = false
        var replyDeadline: ContinuousClock.Instant?
        var cancelRequested = false
        var loaded: FileTransferReader.Batch?
        var nextInBatch = 0
        var sequence = 0
        var operation: Task<Void, Never>?

        init(selection: FileSelection, revision: UInt64, now: ContinuousClock.Instant) {
            progress = Progress(id: UUID(), receiving: false, name: selection.firstName ?? "",
                                total: selection.byteCount, startedAt: now)
            self.revision = revision
            manifestBytes = selection.manifest.count
            reader = FileTransferReader(selection: selection)
        }
    }

    private final class Incoming {
        let progress: Progress
        let wireBytes: Int
        let writer: FileTransferWriter
        var sequence = 0
        var receivedBytes = 0
        var payloads: [Data] = []
        var creditPending = false
        var finishing = false
        var operation: Task<Void, Never>?

        init(id: UUID, byteCount: Int, manifestBytes: Int, folder: any FileReceivingFolder,
             now: ContinuousClock.Instant) {
            progress = Progress(id: id, receiving: true, name: "", total: byteCount, startedAt: now)
            wireBytes = byteCount + manifestBytes
            writer = FileTransferWriter(folder: folder, manifestByteCount: manifestBytes, byteCount: byteCount)
        }
    }

    private let sender: TransferSender
    private let configuration: FileTransferConfiguration
    private let cleanup: FileTransferCleanup
    private let onStart: (UUID, UInt64) -> Void
    private let onFiles: (UUID, [URL]) -> Void
    private let onDiscard: (UUID) -> Bool
    private let onRejectedStart: (UUID, TransferControl.Failure) -> Void
    private let onEvent: (FileTransferEvent) -> Void
    private let now: () -> ContinuousClock.Instant
    private var preparation: Task<Void, Never>?
    private var outgoing: Outgoing?
    private var pendingSelection: (selection: FileSelection, revision: UInt64)?
    private var incoming: Incoming?
    // UUIDs are unique for the life of the channel, including across clipboard preference changes.
    private var knownFileIDs: Set<UUID> = []
    private var pendingTerminals: [TransferControl] = []
    private var isFlushing = false

    init(sender: TransferSender, configuration: FileTransferConfiguration, cleanup: FileTransferCleanup,
         now: @escaping () -> ContinuousClock.Instant,
         onStart: @escaping (UUID, UInt64) -> Void, onFiles: @escaping (UUID, [URL]) -> Void,
         onDiscard: @escaping (UUID) -> Bool, onRejectedStart: @escaping (UUID, TransferControl.Failure) -> Void,
         onEvent: @escaping (FileTransferEvent) -> Void) {
        self.sender = sender
        self.configuration = configuration
        self.cleanup = cleanup
        self.now = now
        self.onStart = onStart
        self.onFiles = onFiles
        self.onDiscard = onDiscard
        self.onRejectedStart = onRejectedStart
        self.onEvent = onEvent
    }

    deinit {
        preparation?.cancel()
    }

    var needsPolling: Bool { outgoing != nil || incoming?.creditPending == true || !pendingTerminals.isEmpty }

    func discardUnstartedSelection() {
        preparation?.cancel()
        preparation = nil
        pendingSelection = nil
        if let outgoing, !outgoing.started { cancel(id: outgoing.progress.id) }
    }

    func startSelection(_ urls: [URL], revision: UInt64) {
        discardUnstartedSelection()
        let confirm = configuration.confirm
        preparation = Task { [weak self] in
            let scan = Task.detached(priority: .utility) { try FileSelection(urls: urls) }
            do {
                let selection = try await withTaskCancellationHandler {
                    try await scan.value
                } onCancel: {
                    scan.cancel()
                }
                guard !Task.isCancelled else { return }
                let approved = if let request = selection.confirmation {
                    await confirm(request)
                } else {
                    true
                }
                guard let self, !Task.isCancelled else { return }
                preparation = nil
                if selection.skippedLinks > 0 { onEvent(.skippedLinks(selection.skippedLinks)) }
                guard approved, selection.firstName != nil else { return }
                if let outgoing, outgoing.sentEnd {
                    pendingSelection = (selection, revision)
                } else {
                    if let outgoing { cancel(id: outgoing.progress.id) }
                    beginSending(selection, revision: revision)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                preparation = nil
                onEvent(.failed(UUID(), .fileTransferFailed))
            }
        }
    }

    private func beginSending(_ selection: FileSelection, revision: UInt64) {
        let startedAt = now()
        let transfer = Outgoing(selection: selection, revision: revision, now: startedAt)
        outgoing = transfer
        onEvent(.progress(transfer.progress.snapshot(at: startedAt)))
        flush()
    }

    func stop() {
        preparation?.cancel()
        preparation = nil
        pendingSelection = nil
        if let outgoing { finishOutgoing(outgoing, event: .cancelled(outgoing.progress.id)) }
        if let incoming {
            finishIncoming(incoming, event: .cancelled(incoming.progress.id), respectingClipboardCommit: false)
        }
        pendingTerminals.removeAll()
    }

    func cancel(id: UUID) {
        if let outgoing, outgoing.progress.id == id {
            if outgoing.sentEnd {
                // The receiving clipboard may already have committed the write.
                guard !outgoing.cancelRequested else { return }
                outgoing.cancelRequested = true
                queueReply(TransferControl(.cancel, id: id))
            } else {
                if outgoing.started { pendingTerminals.append(TransferControl(.cancel, id: id)) }
                finishOutgoing(outgoing, event: .cancelled(id))
                flush()
            }
        } else if let incoming, incoming.progress.id == id {
            cancelIncoming(incoming)
        }
    }

    func receive(_ control: TransferControl) -> Bool {
        let id = control.transferID
        switch control.type {
        case .fileStart:
            receiveStart(control)
            return true
        case .fileProgress:
            receiveCredit(control)
            return true
        case .end where incoming?.progress.id == id:
            if let incoming { receiveEnd(incoming) }
            return true
        case .ack where outgoing?.progress.id == id:
            if let outgoing, outgoing.sentEnd { finishOutgoing(outgoing, event: .completed(id)) }
            return true
        case .cancel, .error:
            let reason = control.reason ?? .fileTransferFailed
            if let incoming, incoming.progress.id == id {
                if control.type == .cancel {
                    cancelIncoming(incoming)
                } else {
                    finishIncoming(incoming, event: .failed(id, reason))
                }
                return true
            }
            if let outgoing, outgoing.progress.id == id {
                finishOutgoing(outgoing, event: control.type == .cancel ? .cancelled(id) : .failed(id, reason))
                return true
            }
        default: break
        }
        return knownFileIDs.contains(id)
    }

    private func receiveStart(_ control: TransferControl) {
        let id = control.transferID
        if let incoming, incoming.progress.id == id {
            reject(incoming, reason: .invalidContent)
            return
        }
        guard !knownFileIDs.contains(id) else { return }
        guard control.contentType == nil, let revision = control.revision, revision > 0,
              let manifestBytes = control.manifestByteCount, (1...FileManifest.maximumManifestBytes).contains(manifestBytes),
              let total = control.byteCount, (0...(FileManifest.maximumWireBytes - manifestBytes)).contains(total) else {
            onRejectedStart(id, .invalidContent)
            onEvent(.failed(id, .invalidContent))
            return
        }
        // Reserve space by refusing new work. An admitted transfer always keeps its terminal reply.
        guard pendingTerminals.count < Self.pendingTerminalLimit else {
            onRejectedStart(id, .fileTransferFailed)
            return
        }
        if let incoming, !reject(incoming, reason: .invalidContent) {
            onRejectedStart(id, .invalidContent)
            return
        }
        let transfer = Incoming(id: id, byteCount: total, manifestBytes: manifestBytes,
                                folder: configuration.receivingFolder, now: now())
        knownFileIDs.insert(id)
        incoming = transfer
        onStart(id, revision)
        onEvent(.progress(transfer.progress.snapshot(at: now())))
    }

    func receive(_ chunk: TransferChunk) -> Bool {
        guard let transfer = incoming, transfer.progress.id == chunk.id else {
            return knownFileIDs.contains(chunk.id)
        }
        let remaining = transfer.wireBytes - transfer.receivedBytes
        guard transfer.operation == nil, !transfer.creditPending, remaining > 0,
              Int(chunk.sequence) == transfer.sequence,
              chunk.payload.count == min(TransferChunk.maximumPayloadSize, remaining) else {
            reject(transfer, reason: .invalidContent)
            return true
        }
        transfer.sequence += 1
        transfer.receivedBytes += chunk.payload.count
        transfer.payloads.append(chunk.payload)
        if transfer.payloads.count == Self.window || transfer.receivedBytes == transfer.wireBytes {
            writeWindow(transfer)
        }
        return true
    }

    func rejectMalformedChunk(id: UUID) {
        if let incoming, incoming.progress.id == id { reject(incoming, reason: .invalidContent) }
    }

    private func writeWindow(_ transfer: Incoming) {
        let payloads = transfer.payloads
        transfer.payloads.removeAll(keepingCapacity: true)
        transfer.operation = Task { [weak self, weak transfer, writer = transfer.writer] in
            do {
                let progress = try await writer.append(payloads)
                guard let self, let transfer, incoming === transfer else { return }
                transfer.operation = nil
                transfer.creditPending = true
                report(transfer.progress, name: progress.fileName, bytes: progress.fileBytes)
                flush()
            } catch {
                guard let self, let transfer, incoming === transfer else { return }
                reject(transfer, reason: reason(for: error))
            }
        }
    }

    private func receiveEnd(_ transfer: Incoming) {
        guard !transfer.finishing else { return }
        guard transfer.operation == nil, !transfer.creditPending,
              transfer.receivedBytes == transfer.wireBytes else {
            reject(transfer, reason: .invalidContent)
            return
        }
        transfer.finishing = true
        transfer.operation = Task { [weak self, weak transfer, writer = transfer.writer] in
            do {
                let urls = try await writer.publish()
                guard let self, let transfer, incoming === transfer else { return }
                transfer.operation = nil
                onFiles(transfer.progress.id, urls)
            } catch {
                guard let self, let transfer, incoming === transfer else { return }
                reject(transfer, reason: reason(for: error))
            }
        }
    }

    func finishClipboardDelivery(id: UUID, result: ClipboardWriteResult) {
        guard let incoming, incoming.progress.id == id, incoming.finishing, incoming.operation == nil else { return }
        switch result {
        case .written:
            self.incoming = nil
            queueReply(TransferControl(.ack, id: id))
            onEvent(.completed(id))
        case .changed:
            cancelIncoming(incoming)
        case .failed:
            reject(incoming, reason: .clipboardWriteFailed)
        }
    }

    @discardableResult
    private func reject(_ transfer: Incoming, reason: TransferControl.Failure) -> Bool {
        let id = transfer.progress.id
        guard finishIncoming(transfer, event: .failed(id, reason)) else { return false }
        queueReply(TransferControl(.error, id: id, reason: reason))
        return true
    }

    private func cancelIncoming(_ transfer: Incoming) {
        let id = transfer.progress.id
        if finishIncoming(transfer, event: .cancelled(id)) {
            queueReply(TransferControl(.cancel, id: id))
        }
    }

    @discardableResult
    private func finishIncoming(
        _ transfer: Incoming, event: FileTransferEvent, respectingClipboardCommit: Bool = true
    ) -> Bool {
        let discarded = onDiscard(transfer.progress.id)
        guard discarded || !respectingClipboardCommit else { return false }
        incoming = nil
        transfer.operation?.cancel()
        cleanup.discard(transfer.writer)
        if discarded { onEvent(event) }
        return true
    }

    private func finishOutgoing(_ transfer: Outgoing, event: FileTransferEvent) {
        outgoing = nil
        transfer.operation?.cancel()
        onEvent(event)
        if let pendingSelection {
            self.pendingSelection = nil
            beginSending(pendingSelection.selection, revision: pendingSelection.revision)
        }
    }

    private func receiveCredit(_ control: TransferControl) {
        guard let transfer = outgoing, transfer.progress.id == control.transferID,
              let batch = transfer.loaded, transfer.nextInBatch == batch.packets.count,
              control.nextSequence == transfer.sequence else { return }
        transfer.loaded = nil
        transfer.nextInBatch = 0
        transfer.replyDeadline = nil
        report(transfer.progress, name: batch.fileName, bytes: batch.fileBytes)
        flush()
    }

    private func report(_ progress: Progress, name: String?, bytes: Int) {
        let name = name ?? progress.name
        guard bytes > progress.reportedBytes || name != progress.name else { return }
        progress.reportedBytes = bytes
        progress.name = name
        onEvent(.progress(progress.snapshot(at: now())))
    }

    private func reason(for error: any Error) -> TransferControl.Failure {
        if case FileTransferFault.invalidContent = error { return .invalidContent }
        return .fileTransferFailed
    }

    private func queueReply(_ control: TransferControl) {
        pendingTerminals.append(control)
        flush()
    }

    func flush() {
        guard !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }
        if let outgoing, let deadline = outgoing.replyDeadline, now() >= deadline {
            let id = outgoing.progress.id
            if !outgoing.cancelRequested { pendingTerminals.append(TransferControl(.cancel, id: id)) }
            finishOutgoing(outgoing, event: .failed(id, .fileTransferFailed))
        }
        while let control = pendingTerminals.first {
            guard sender.send(control) else { return }
            pendingTerminals.removeFirst()
        }
        if let incoming, incoming.creditPending {
            incoming.creditPending = false
            let credit = TransferControl(.fileProgress, id: incoming.progress.id, nextSequence: incoming.sequence)
            guard sender.send(credit) else {
                incoming.creditPending = true
                return
            }
        }
        if let outgoing { flushOutgoing(outgoing) }
    }

    private func flushOutgoing(_ transfer: Outgoing) {
        guard !transfer.sentEnd, transfer.operation == nil, sender.hasCapacity else { return }

        if !transfer.started {
            let start = TransferControl(.fileStart, id: transfer.progress.id, byteCount: transfer.progress.total,
                                        manifestByteCount: transfer.manifestBytes, revision: transfer.revision)
            transfer.started = true
            knownFileIDs.insert(start.transferID)
            guard sender.send(start) else {
                transfer.started = false
                knownFileIDs.remove(start.transferID)
                return
            }
            guard outgoing === transfer else { return }
        }

        if let batch = transfer.loaded {
            for _ in 0..<Self.framesPerTurn {
                guard outgoing === transfer, transfer.nextInBatch < batch.packets.count else { return }
                let index = transfer.nextInBatch
                transfer.nextInBatch += 1
                transfer.sequence += 1
                if transfer.nextInBatch == batch.packets.count {
                    transfer.replyDeadline = now() + Self.peerReplyTimeout
                }
                guard sender.sendChunk(batch.packets[index]) else {
                    transfer.replyDeadline = nil
                    transfer.nextInBatch -= 1
                    transfer.sequence -= 1
                    return
                }
            }
        } else {
            let wireSize = transfer.manifestBytes + transfer.progress.total
            let totalFrames = (wireSize + TransferChunk.maximumPayloadSize - 1) / TransferChunk.maximumPayloadSize
            if transfer.sequence == totalFrames {
                transfer.sentEnd = true
                transfer.replyDeadline = now() + Self.peerReplyTimeout
                if !sender.send(TransferControl(.end, id: transfer.progress.id)) {
                    transfer.sentEnd = false
                    transfer.replyDeadline = nil
                }
            } else if sender.hasCapacity {
                readWindow(transfer)
            }
        }
    }

    private func readWindow(_ transfer: Outgoing) {
        let id = transfer.progress.id
        let sequence = transfer.sequence
        transfer.operation = Task { [weak self, weak transfer, reader = transfer.reader] in
            do {
                let batch = try await reader.readBatch(id: id, startingAt: sequence, limit: Self.window)
                guard let self, let transfer, outgoing === transfer else { return }
                transfer.operation = nil
                transfer.loaded = batch
                flush()
            } catch {
                guard let self, let transfer, outgoing === transfer else { return }
                pendingTerminals.append(TransferControl(.error, id: id, reason: .fileTransferFailed))
                finishOutgoing(transfer, event: .failed(id, .fileTransferFailed))
                flush()
            }
        }
    }
}
