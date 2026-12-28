import Foundation
import RemoteCore
import Synchronization
import Testing

@Test func debugLogKeepsOnlyTheNewest30MinutesAnd20MegabytesAcrossLaunches() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_750_000_000)
    let time = Mutex(start)
    let now: @Sendable () -> Date = { time.withLock { $0 } }
    do {
        let log = RollingDebugLog(directory: directory, now: now)
        log.record("older by time")
        _ = try await log.snapshot()

        time.withLock { $0 = start.addingTimeInterval(60) }
        log.record("older by size " + String(repeating: "a", count: 11_000_000))
        _ = try await log.snapshot()

        time.withLock { $0 = start.addingTimeInterval(120) }
        log.record("kept by size " + String(repeating: "b", count: 10_000_000))
        _ = try await log.snapshot()
    }
    let reopened = RollingDebugLog(directory: directory, now: now)
    let withinLimit = try await reopened.snapshot()
    #expect(withinLimit.count <= 20_000_000)
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
    let bytes = try files.reduce(0) { total, file in
        total + (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
    #expect(bytes == withinLimit.count)
    #expect(String(decoding: withinLimit, as: UTF8.self).contains("kept by size"))
    #expect(!String(decoding: withinLimit, as: UTF8.self).contains("older by size"))

    time.withLock { $0 = start.addingTimeInterval(1_920) }
    let atLimit = try await reopened.snapshot()
    #expect(!atLimit.isEmpty)
    time.withLock { $0 = start.addingTimeInterval(1_921) }
    let expired = try await reopened.snapshot()
    #expect(expired.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func debugLogWritesBatchesAndStopsWakingWhenIdle() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let clockReads = Mutex(0)
    let log = RollingDebugLog(directory: directory) {
        clockReads.withLock { $0 += 1 }
        return Date(timeIntervalSince1970: 1_750_000_000)
    }

    // This spans the former one-second timer even before any input has been recorded.
    try await Task.sleep(for: .milliseconds(1_250))
    #expect(clockReads.withLock { $0 } == 0)
    log.record("mouseDown eventID=1")
    log.record("mouseUp eventID=2")

    var saved = ""
    repeat {
        try await Task.sleep(for: .milliseconds(50))
        if let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) {
            saved = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        }
    } while !saved.contains("mouseUp eventID=2")
    #expect(saved.contains("mouseDown eventID=1"))
    let readsAfterWrite = clockReads.withLock { $0 }
    try await Task.sleep(for: .milliseconds(1_250))
    #expect(clockReads.withLock { $0 } == readsAfterWrite)
    await log.persist()
}
