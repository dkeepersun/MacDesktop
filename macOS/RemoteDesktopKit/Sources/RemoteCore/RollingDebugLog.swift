import Foundation
import OSLog
import Synchronization

/// Keeps the app's debug input messages available after unified logging discards them.
public final class RollingDebugLog: Sendable {
    package static let retention: TimeInterval = 30 * 60
    private static let byteLimit = 20_000_000
    private static let pendingLimit = 4_096

    private struct Record {
        let second: Int64
        let message: String
    }

    private struct Segment {
        let second: Int64
        let bytes: Int
    }

    private struct PendingBatch {
        var records: [Record] = []
        var flushScheduled = false
    }

    package let directory: URL
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "diagnostic-debug-log", qos: .utility)
    private let pending = Mutex(PendingBatch())
    private let segments = Mutex<[Segment]?>(nil)
    private let cleanupTimer: any DispatchSourceTimer

    package init(directory: URL, now: @escaping @Sendable () -> Date = { .now }) {
        self.directory = directory
        self.now = now
        cleanupTimer = DispatchSource.makeTimerSource(queue: queue)
        cleanupTimer.setEventHandler { [weak self] in
            guard let self, FileManager.default.fileExists(atPath: self.directory.path) else { return }
            _ = try? self.flush()
        }
        let cleanupInterval: DispatchTimeInterval = .seconds(60)
        cleanupTimer.schedule(deadline: .now() + cleanupInterval, repeating: cleanupInterval, leeway: .seconds(5))
        cleanupTimer.resume()
    }

    deinit { cleanupTimer.cancel() }

    package func record(_ message: String) {
        let record = Record(second: Self.second(now()), message: message)
        let scheduleFlush = pending.withLock { batch in
            if batch.records.count == Self.pendingLimit { batch.records.removeFirst(Self.pendingLimit / 4) }
            batch.records.append(record)
            guard !batch.flushScheduled else { return false }
            batch.flushScheduled = true
            return true
        }
        guard scheduleFlush else { return }
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self else { return }
            let hasRecords = self.pending.withLock { batch in
                batch.flushScheduled = false
                return !batch.records.isEmpty
            }
            if hasRecords { _ = try? self.flush() }
        }
    }

    package func persist() async {
        await withCheckedContinuation { continuation in
            queue.async {
                _ = try? self.flush()
                continuation.resume()
            }
        }
    }

    package func snapshot() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let retained = try self.flush()
                    var result = Data()
                    for segment in retained {
                        result.append(try Data(contentsOf: self.file(for: segment.second)))
                    }
                    return result
                })
            }
        }
    }

    private func flush() throws -> [Segment] {
        let cutoff = Int64(now().addingTimeInterval(-Self.retention).timeIntervalSince1970.rounded(.up))
        let manager = FileManager.default
        return try segments.withLock { cached in
            var retained: [Segment]
            if let cached {
                retained = cached
            } else {
                try manager.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                retained = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
                    .compactMap { url in
                        guard url.pathExtension == "log", let second = Int64(url.deletingPathExtension().lastPathComponent),
                              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                        else { return nil }
                        return Segment(second: second, bytes: size)
                    }.sorted { $0.second < $1.second }
            }

            do {
                var bytes = retained.reduce(0) { $0 + $1.bytes }
                func removeOldest() throws {
                    let oldest = retained[0]
                    try manager.removeItem(at: file(for: oldest.second))
                    bytes -= oldest.bytes
                    retained.removeFirst()
                }

                while let oldest = retained.first, oldest.second < cutoff || bytes > Self.byteLimit {
                    try removeOldest()
                }

                let batch = pending.withLock { batch in
                    let records = batch.records
                    batch.records = []
                    return records
                }
                let groups = Dictionary(grouping: batch.filter { $0.second >= cutoff }, by: \.second)
                for (second, records) in groups.sorted(by: { $0.key < $1.key }) {
                    let date = Date(timeIntervalSince1970: TimeInterval(second)).ISO8601Format()
                    var lines: [Data] = []
                    var addedBytes = 0
                    for record in records.reversed() {
                        let line = Data("\(date) debug input \(record.message)\n".utf8)
                        guard addedBytes + line.count <= Self.byteLimit else { break }
                        addedBytes += line.count
                        lines.append(line)
                    }
                    guard addedBytes > 0 else { continue }
                    var data = Data(capacity: addedBytes)
                    for line in lines.reversed() { data.append(line) }
                    // After a clock adjustment, newer segments still take priority over this batch.
                    let newerBytes = retained.lazy.filter { $0.second > second }.reduce(0) { $0 + $1.bytes }
                    guard newerBytes + data.count <= Self.byteLimit else { continue }
                    while bytes + data.count > Self.byteLimit { try removeOldest() }

                    let url = file(for: second)
                    if let index = retained.firstIndex(where: { $0.second == second }) {
                        let handle = try FileHandle(forWritingTo: url)
                        defer { try? handle.close() }
                        try handle.seekToEnd()
                        try handle.write(contentsOf: data)
                        retained[index] = Segment(second: second, bytes: retained[index].bytes + data.count)
                    } else {
                        try data.write(to: url, options: .atomic)
                        retained.append(Segment(second: second, bytes: data.count))
                        retained.sort { $0.second < $1.second }
                    }
                    bytes += data.count
                }
                cached = retained
                return retained
            } catch {
                // Re-read file sizes after any partial write or external cache cleanup.
                cached = nil
                throw error
            }
        }
    }

    private func file(for second: Int64) -> URL {
        directory.appending(path: "\(second).log")
    }

    private static func second(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded(.down))
    }
}

package func logInputDebug(_ message: String, logger: Logger, rollingLog: RollingDebugLog?) {
    logger.debug("\(message, privacy: .public)")
    rollingLog?.record(message)
}
