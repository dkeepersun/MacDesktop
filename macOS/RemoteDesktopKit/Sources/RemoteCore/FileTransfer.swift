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
    case receivedDrop([URL])
}

package struct UnfinishedFileTransfers: Equatable {
    package private(set) var itemCount: Int
    package private(set) var uncountedBatchCount: Int

    package init(itemCount: Int = 0, uncountedBatchCount: Int = 0) {
        self.itemCount = itemCount
        self.uncountedBatchCount = uncountedBatchCount
    }

    package mutating func add(_ other: Self) {
        itemCount += other.itemCount
        uncountedBatchCount += other.uncountedBatchCount
    }
}

@MainActor final class FileTransfer {
    // The sender waits for the disk acknowledgement after every window.
    private static let window = 32
    private static let framesPerTurn = 4
    private static let pendingTerminalLimit = 32
    private static let peerReplyTimeout: Duration = .seconds(60)

    enum Delivery {
        case clipboard(UInt64)
        case finder

        init?(start: TransferControl) {
            switch (start.destination, start.revision) {
            case (.finder?, nil): self = .finder
            case (nil, let revision?) where revision > 0: self = .clipboard(revision)
            default: return nil
            }
        }

        var isClipboard: Bool {
            if case .clipboard = self { return true }
            return false
        }
    }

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
        let delivery: Delivery
        let manifestBytes: Int
        let itemCount: Int
        let reader: FileTransferReader
        var started = false
        var readyToEnd = false
        var sentEnd = false
        var replyDeadline: ContinuousClock.Instant?
        var cancelRequested = false
        var loaded: FileTransferReader.Batch?
        var nextInBatch = 0
        var sequence = 0
        var operation: Task<Void, Never>?

        init(id: UUID, selection: FileSelection, delivery: Delivery, now: ContinuousClock.Instant) {
            progress = Progress(id: id, receiving: false, name: selection.firstName ?? "",
                                total: selection.byteCount, startedAt: now)
            self.delivery = delivery
            manifestBytes = selection.manifest.count
            itemCount = selection.itemCount
            reader = FileTransferReader(selection: selection)
        }
    }

    private final class Incoming {
        let progress: Progress
        let delivery: Delivery
        let wireBytes: Int
        let writer: FileTransferWriter
        var itemCount: Int?
        var sequence = 0
        var receivedBytes = 0
        var payloads: [Data] = []
        var creditPending = false
        var finishing = false
        var operation: Task<Void, Never>?

        init(id: UUID, byteCount: Int, manifestBytes: Int, itemCount: Int?, delivery: Delivery,
             folder: any FileReceivingFolder, now: ContinuousClock.Instant) {
            progress = Progress(id: id, receiving: true, name: "", total: byteCount, startedAt: now)
            self.delivery = delivery
            self.itemCount = itemCount
            wireBytes = byteCount + manifestBytes
            writer = FileTransferWriter(folder: folder, manifestByteCount: manifestBytes, byteCount: byteCount)
        }
    }

    private let sender: TransferSender
    private let configuration: FileTransferConfiguration
    private let onStart: (UUID, UInt64) -> Void
    private let onFiles: (UUID, [URL]) -> Void
    private let onDiscard: (UUID, Bool) -> Bool
    private let onRejectedStart: (UUID, TransferControl.Failure) -> Void
    private let onEvent: (FileTransferEvent) -> Void
    private let now: () -> ContinuousClock.Instant
    private var preparation: (id: UUID, task: Task<Void, Never>, delivery: Delivery, itemCount: Int)?
    private var outgoing: Outgoing?
    private var pendingSelection: (id: UUID, selection: FileSelection, delivery: Delivery)?
    private var queuedDrops: [[URL]] = []
    private var queuedClipboardSelection: (id: UUID, urls: [URL], revision: UInt64)?
    private var waitingForClipboardPolicy = false
    private var incoming: Incoming?
    // File transfer UUIDs stay unique across clipboard preference changes.
    private var knownFileIDs: Set<UUID> = []
    private var pendingTerminals: [TransferControl] = []
    private var isFlushing = false

    init(sender: TransferSender, configuration: FileTransferConfiguration,
         now: @escaping () -> ContinuousClock.Instant,
         onStart: @escaping (UUID, UInt64) -> Void, onFiles: @escaping (UUID, [URL]) -> Void,
         onDiscard: @escaping (UUID, Bool) -> Bool, onRejectedStart: @escaping (UUID, TransferControl.Failure) -> Void,
         onEvent: @escaping (FileTransferEvent) -> Void) {
        self.sender = sender
        self.configuration = configuration
        self.now = now
        self.onStart = onStart
        self.onFiles = onFiles
        self.onDiscard = onDiscard
        self.onRejectedStart = onRejectedStart
        self.onEvent = onEvent
    }

    deinit {
        preparation?.task.cancel()
    }

    var needsPolling: Bool {
        outgoing != nil || !queuedDrops.isEmpty || queuedClipboardSelection != nil ||
            incoming?.creditPending == true || !pendingTerminals.isEmpty
    }

    var unfinishedTransfers: UnfinishedFileTransfers {
        let sending = if let outgoing, !outgoing.cancelRequested { outgoing.itemCount } else { 0 }
        let active = sending + (incoming?.itemCount ?? 0)
        let preparing = (preparation?.itemCount ?? 0) + (pendingSelection?.selection.itemCount ?? 0)
        let queued = queuedDrops.reduce(0) { $0 + $1.count } + (queuedClipboardSelection?.urls.count ?? 0)
        let uncountedBatchCount = incoming != nil && incoming?.itemCount == nil ? 1 : 0
        return UnfinishedFileTransfers(itemCount: active + preparing + queued, uncountedBatchCount: uncountedBatchCount)
    }

    func discardUnstartedClipboardSelection() {
        queuedClipboardSelection = nil
        cancelUnstartedClipboardWork()
    }

    private func cancelUnstartedClipboardWork() {
        discardClipboardPreparation()
        if let outgoing, !outgoing.started, outgoing.delivery.isClipboard {
            cancel(id: outgoing.progress.id)
        }
    }

    @discardableResult
    private func discardClipboardPreparation() -> [UUID] {
        var discarded: [UUID] = []
        if let preparation, preparation.delivery.isClipboard {
            self.preparation = nil
            preparation.task.cancel()
            discarded.append(preparation.id)
        }
        if let pendingSelection, pendingSelection.delivery.isClipboard {
            self.pendingSelection = nil
            discarded.append(pendingSelection.id)
        }
        return discarded
    }

    func startSelection(_ urls: [URL], delivery: Delivery) {
        switch delivery {
        case .finder:
            queuedDrops.append(urls)
            flush()
        case let .clipboard(revision):
            // An explicit drop that the window already accepted keeps its place.
            if preparation?.delivery.isClipboard == false || outgoing?.delivery.isClipboard == false ||
                !queuedDrops.isEmpty {
                queuedClipboardSelection = (UUID(), urls, revision)
            } else {
                cancelUnstartedClipboardWork()
                prepareSelection(urls, delivery: delivery)
            }
        }
    }

    private func prepareSelection(_ urls: [URL], delivery: Delivery, id: UUID = UUID()) {
        let confirm = configuration.confirm
        let threshold = configuration.confirmationThresholdBytes
        let task = Task { [weak self] in
            let scan = Task.detached(priority: .utility) {
                try FileSelection(urls: urls, confirmationThreshold: threshold)
            }
            do {
                let selection = try await withTaskCancellationHandler {
                    try await scan.value
                } onCancel: {
                    scan.cancel()
                }
                guard !Task.isCancelled else { return }
                self?.preparation?.itemCount = selection.itemCount
                let approved = if let request = selection.confirmation {
                    await confirm(request)
                } else {
                    true
                }
                guard let self, !Task.isCancelled else { return }
                if selection.skippedLinks > 0 { onEvent(.skippedLinks(selection.skippedLinks)) }
                guard !Task.isCancelled else { return }
                guard approved, selection.firstName != nil else {
                    preparation = nil
                    return
                }
                if let outgoing, !outgoing.sentEnd {
                    // Cancelling flushes the queue. Keep the slot reserved until the replacement is installed.
                    cancel(id: outgoing.progress.id)
                    guard !Task.isCancelled else { return }
                }
                preparation = nil
                if outgoing != nil {
                    pendingSelection = (id, selection, delivery)
                } else {
                    beginSending(selection, delivery: delivery, id: id)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                preparation = nil
                onEvent(.failed(id, .fileTransferFailed))
            }
        }
        preparation = (id, task, delivery, urls.count)
    }

    private func beginSending(_ selection: FileSelection, delivery: Delivery, id: UUID) {
        let startedAt = now()
        let transfer = Outgoing(id: id, selection: selection, delivery: delivery, now: startedAt)
        outgoing = transfer
        onEvent(.progress(transfer.progress.snapshot(at: startedAt)))
        flush()
    }

    func stop() {
        preparation?.task.cancel()
        preparation = nil
        pendingSelection = nil
        queuedDrops = []
        queuedClipboardSelection = nil
        waitingForClipboardPolicy = false
        if let outgoing { finishOutgoing(outgoing, event: .cancelled(outgoing.progress.id)) }
        if let incoming {
            finishIncoming(incoming, event: .cancelled(incoming.progress.id), respectingClipboardCommit: false)
        }
        pendingTerminals.removeAll()
    }

    func resetClipboardTransfers(awaitingPolicyAck: Bool) {
        var discarded = discardClipboardPreparation()
        if let queuedClipboardSelection {
            self.queuedClipboardSelection = nil
            discarded.append(queuedClipboardSelection.id)
        }
        if let outgoing, outgoing.delivery.isClipboard {
            // Once fileStart was sent, the host must retire that transfer before another starts.
            if awaitingPolicyAck, outgoing.started { waitingForClipboardPolicy = true }
            finishOutgoing(outgoing, event: .cancelled(outgoing.progress.id))
        }
        if let incoming, incoming.delivery.isClipboard {
            finishIncoming(incoming, event: .cancelled(incoming.progress.id), respectingClipboardCommit: false)
        }
        for id in discarded { onEvent(.cancelled(id)) }
    }

    func clipboardPolicyAcknowledged() {
        waitingForClipboardPolicy = false
    }

    func cancel(id: UUID) {
        if let outgoing, outgoing.progress.id == id {
            if outgoing.sentEnd {
                // The receiving clipboard may already have committed the write.
                guard !outgoing.cancelRequested else { return }
                outgoing.cancelRequested = true
                queueReply(TransferControl(.fileCancel, id: id))
            } else {
                if outgoing.started { pendingTerminals.append(TransferControl(.fileCancel, id: id)) }
                finishOutgoing(outgoing, event: .cancelled(id))
                flush()
            }
        } else if let incoming, incoming.progress.id == id {
            cancelIncoming(incoming)
        }
    }

    func receiveAck(id: UUID) {
        if let outgoing, outgoing.progress.id == id, outgoing.sentEnd {
            finishOutgoing(outgoing, event: .completed(id))
        }
    }

    func receiveTermination(id: UUID, failure: TransferControl.Failure?) {
        if let incoming, incoming.progress.id == id {
            if let failure {
                finishIncoming(incoming, event: .failed(id, failure))
            } else {
                cancelIncoming(incoming)
            }
        } else if let outgoing, outgoing.progress.id == id {
            let event = failure.map { FileTransferEvent.failed(id, $0) } ?? .cancelled(id)
            finishOutgoing(outgoing, event: event)
        }
    }

    func receiveStart(_ control: TransferControl) {
        let id = control.transferID
        if let incoming, incoming.progress.id == id {
            reject(incoming, reason: .invalidContent)
            return
        }
        guard !knownFileIDs.contains(id) else { return }
        guard control.contentType == nil, let delivery = Delivery(start: control),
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
        let itemCount = control.itemCount.flatMap { (1...manifestBytes).contains($0) ? $0 : nil }
        let transfer = Incoming(id: id, byteCount: total, manifestBytes: manifestBytes, itemCount: itemCount,
                                delivery: delivery, folder: configuration.receivingFolder, now: now())
        knownFileIDs.insert(id)
        incoming = transfer
        if case let .clipboard(revision) = delivery { onStart(id, revision) }
        onEvent(.progress(transfer.progress.snapshot(at: now())))
    }

    func receive(_ chunk: TransferChunk) {
        guard let transfer = incoming, transfer.progress.id == chunk.id else { return }
        let remaining = transfer.wireBytes - transfer.receivedBytes
        guard transfer.operation == nil, !transfer.creditPending, remaining > 0,
              Int(chunk.sequence) == transfer.sequence,
              chunk.payload.count == min(TransferChunk.maximumPayloadSize, remaining) else {
            reject(transfer, reason: .invalidContent)
            return
        }
        transfer.sequence += 1
        transfer.receivedBytes += chunk.payload.count
        transfer.payloads.append(chunk.payload)
        if transfer.payloads.count == Self.window || transfer.receivedBytes == transfer.wireBytes {
            writeWindow(transfer)
        }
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
                transfer.itemCount = progress.itemCount ?? transfer.itemCount
                report(transfer.progress, name: progress.fileName, bytes: progress.fileBytes)
                flush()
            } catch {
                guard let self, let transfer, incoming === transfer else { return }
                reject(transfer, reason: reason(for: error))
            }
        }
    }

    func receiveEnd(id: UUID) {
        guard let transfer = incoming, transfer.progress.id == id, !transfer.finishing else { return }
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
                switch transfer.delivery {
                case .clipboard:
                    onFiles(id, urls)
                case .finder:
                    completeIncoming(id: id)
                    onEvent(.receivedDrop(urls))
                }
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
            completeIncoming(id: id)
        case .changed:
            cancelIncoming(incoming)
        case .failed:
            reject(incoming, reason: .clipboardWriteFailed)
        }
    }

    private func completeIncoming(id: UUID) {
        incoming = nil
        queueReply(TransferControl(.fileAck, id: id))
        onEvent(.completed(id))
    }

    @discardableResult
    private func reject(_ transfer: Incoming, reason: TransferControl.Failure) -> Bool {
        let id = transfer.progress.id
        guard finishIncoming(transfer, event: .failed(id, reason)) else { return false }
        queueReply(TransferControl(.fileError, id: id, reason: reason))
        return true
    }

    private func cancelIncoming(_ transfer: Incoming) {
        let id = transfer.progress.id
        if finishIncoming(transfer, event: .cancelled(id)) {
            queueReply(TransferControl(.fileCancel, id: id))
        }
    }

    @discardableResult
    private func finishIncoming(
        _ transfer: Incoming, event: FileTransferEvent, respectingClipboardCommit: Bool = true
    ) -> Bool {
        guard !transfer.delivery.isClipboard || onDiscard(transfer.progress.id, respectingClipboardCommit) else {
            return false
        }
        incoming = nil
        transfer.operation?.cancel()
        Task { [writer = transfer.writer] in await writer.discard() }
        onEvent(event)
        return true
    }

    private func finishOutgoing(_ transfer: Outgoing, event: FileTransferEvent) {
        outgoing = nil
        transfer.operation?.cancel()
        onEvent(event)
        if let pendingSelection {
            self.pendingSelection = nil
            beginSending(pendingSelection.selection, delivery: pendingSelection.delivery, id: pendingSelection.id)
        }
    }

    func receiveCredit(_ control: TransferControl) {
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
        if case FileTransferFault.sourceChanged = error { return .sourceChanged }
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
            if !outgoing.cancelRequested { pendingTerminals.append(TransferControl(.fileCancel, id: id)) }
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
        guard !waitingForClipboardPolicy else { return }
        if let outgoing {
            flushOutgoing(outgoing)
        } else if preparation == nil {
            if !queuedDrops.isEmpty {
                prepareSelection(queuedDrops.removeFirst(), delivery: .finder)
            } else if let queuedClipboardSelection {
                self.queuedClipboardSelection = nil
                prepareSelection(queuedClipboardSelection.urls, delivery: .clipboard(queuedClipboardSelection.revision),
                                 id: queuedClipboardSelection.id)
            }
        }
    }

    private func flushOutgoing(_ transfer: Outgoing) {
        guard !transfer.sentEnd, transfer.operation == nil, sender.hasCapacity else { return }

        if !transfer.started {
            var start = TransferControl(.fileStart, id: transfer.progress.id, byteCount: transfer.progress.total,
                                        manifestByteCount: transfer.manifestBytes, itemCount: transfer.itemCount)
            switch transfer.delivery {
            case let .clipboard(revision): start.revision = revision
            case .finder: start.destination = .finder
            }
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
        } else if transfer.readyToEnd {
            transfer.sentEnd = true
            transfer.replyDeadline = now() + Self.peerReplyTimeout
            if !sender.send(TransferControl(.fileEnd, id: transfer.progress.id)) {
                transfer.sentEnd = false
                transfer.replyDeadline = nil
            }
        } else if sender.hasCapacity {
            readWindow(transfer)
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
                transfer.readyToEnd = batch == nil
                flush()
            } catch {
                guard let self, let transfer, outgoing === transfer else { return }
                let failure = reason(for: error)
                pendingTerminals.append(TransferControl(.fileError, id: id, reason: failure))
                finishOutgoing(transfer, event: .failed(id, failure))
                flush()
            }
        }
    }
}
