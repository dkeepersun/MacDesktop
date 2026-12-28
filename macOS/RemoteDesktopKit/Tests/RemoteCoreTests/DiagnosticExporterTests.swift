import Foundation
@testable import RemoteCore
import Synchronization
import Testing

@Test func exportWritesASanitizedZIPWithCurrentAppLogsAndSessionStatistics() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let querySecret = "query-secret-12345"
    let credential = "test-device-credential-654"
    let password = "test-password-987"
    let subsystem = "com.dkeepersun.macdesktop.controller"
    let log = RollingDebugLog(directory: directory.appending(path: "debug"), now: { now })
    log.record("sendInput type=mouseDown eventID=42 accepted=true")
    let readRequest = Mutex<(subsystem: String, since: Date, onMainThread: Bool)?>(nil)
    let exporter = DiagnosticExporter(role: .controller, debugLog: log, now: { now }) { requestedSubsystem, since in
        readRequest.withLock { $0 = (requestedSubsystem, since, Thread.isMainThread) }
        return .system([
            .init(date: now, subsystem: subsystem, category: "Signaling", level: "info", message: "connected"),
            .init(date: now, subsystem: subsystem, category: "input", level: "debug", message: "inputEcho eventID=42"),
            .init(date: now, subsystem: subsystem, category: "Signaling", level: "info",
                  message: "{\"deviceCredential\":\"\(credential)\",\n\"password\":\"\(password)\"}"),
            .init(date: now, subsystem: subsystem, category: "Signaling", level: "info",
                  message: "登录失败，密码：\(password)"),
            .init(date: now, subsystem: "com.dkeepersun.macdesktop.host", category: "input", level: "info",
                  message: "other app"),
            .init(date: now.addingTimeInterval(-1_801), subsystem: subsystem, category: "input", level: "info",
                  message: "expired log"),
        ])
    }
    let archive = try await Task { @MainActor in
        var result: Result<URL, any Error>?
        exporter.startExport(
            to: directory, version: "1.2.3", build: "42", sessionStatistics: "输入回显 RTT：14 ms",
            appStatus: ["辅助功能：已开启"],
            serverAddress: "https://user:\(password)@example.test:9443/\(credential)?key=\(querySecret)#fragment"
        ) { result = $0 }
        await exporter.finishPendingWork()
        let completed = try #require(result).get()
        var exportedWhileClosing = false
        exporter.startExport(
            to: directory, version: "1.2.3", build: "42", sessionStatistics: nil,
            appStatus: [], serverAddress: "localhost"
        ) { _ in exportedWhileClosing = true }
        await exporter.finishPendingWork()
        #expect(!exportedWhileClosing)
        return completed
    }.value
    let request = try #require(readRequest.withLock { $0 })
    #expect(!request.onMainThread)
    #expect(request.subsystem == subsystem)
    #expect(request.since == now.addingTimeInterval(-1_800))
    #expect(archive.deletingLastPathComponent().path == directory.path)
    #expect(archive.lastPathComponent == "控制端-1.2.3-2025-06-15_15-06-40Z.zip")

    let extracted = directory.appending(path: "extracted")
    let unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unzip.arguments = ["-q", archive.path, "-d", extracted.path]
    try unzip.run()
    unzip.waitUntilExit()
    try #require(unzip.terminationStatus == 0)
    let contents = try FileManager.default.contentsOfDirectory(atPath: extracted.path)
    #expect(Set(contents) == ["app.txt", "session.txt", "unified.log", "debug-input.log"])
    func read(_ name: String) throws -> String {
        try String(contentsOf: extracted.appending(path: name), encoding: .utf8)
    }
    let metadata = try read("app.txt")
    #expect(metadata.contains("App 版本：1.2.3"))
    #expect(metadata.contains("构建号：42"))
    #expect(metadata.contains("协议版本：2"))
    #expect(metadata.contains("macOS："))
    let model = try #require(metadata.split(separator: "\n").first { $0.hasPrefix("机型：") })
    #expect(model.dropFirst("机型：".count).contains("Mac"))
    #expect(metadata.contains("辅助功能：已开启"))
    #expect(metadata.contains("Go 服务地址：https://example.test:9443\n"))
    #expect(metadata.contains("异常退出后，从上次运行恢复的诊断数据最多可能缺少退出前约 1 分钟的记录。"))
    #expect(try read("session.txt") == "输入回显 RTT：14 ms\n")
    let unified = try read("unified.log")
    #expect(unified.contains("info Signaling connected"))
    #expect(unified.contains("debug input inputEcho eventID=42"))
    #expect(!unified.contains("other app"))
    #expect(!unified.contains("expired log"))
    #expect(try read("debug-input.log").contains("mouseDown eventID=42"))
    for secret in [querySecret, credential, password] {
        for name in contents { #expect(try !read(name).contains(secret)) }
    }
}

// The checkpoint loop runs on the main actor, which the other @MainActor tests in this process share. On a
// loaded Mac that queue held back its first 10 ms sleep for over 6 s, so the test waits for the loop to stop
// rather than for a deadline; the time limit only ends a loop that never stops (DKS-589).
@Test(.timeLimit(.minutes(1))) @MainActor
func exportRestoresSessionAndRecentLogsFromPeriodicCheckpointAfterRelaunch() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = directory.appending(path: "cache")
    let start = Date(timeIntervalSince1970: 1_750_000_000)
    let subsystem = "com.dkeepersun.macdesktop.host"
    let flushAllowed = DispatchSemaphore(value: 0)
    let firstFlush = Mutex(true)
    let previousLog = RollingDebugLog(directory: cache) {
        // Hold the rolling writer before its first directory access.
        let shouldWait = firstFlush.withLock { pending in
            let wasPending = pending
            pending = false
            return wasPending
        }
        if shouldWait {
            // Released below once the checkpoints are written, or by the defer if the test ends early.
            flushAllowed.wait()
        }
        return start
    }
    defer { flushAllowed.signal() }
    let previous = DiagnosticExporter(
        role: .host, debugLog: previousLog, now: { start }, checkpointInterval: .milliseconds(10)
    ) {
        _, _ in .currentProcess([
            .init(date: start, subsystem: subsystem, category: "Signaling", level: "info", message: "prior connection"),
            .init(date: start.addingTimeInterval(-1_600), subsystem: subsystem, category: "input",
                  level: "info", message: "expired since relaunch"),
            .init(date: start, subsystem: subsystem, category: "Signaling", level: "info", message: "credential: fake-secret"),
        ])
    }
    var checkpointCount = 0
    // The third call comes only after the second checkpoint is written, and stops the loop.
    let stopped = AsyncStream<Void>.makeStream()
    previous.startCheckpointing {
        checkpointCount += 1
        switch checkpointCount {
        case 1:
            #expect(!FileManager.default.fileExists(atPath: cache.path))
            return "主机画面会话汇总\n平均编码耗时：6 ms"
        case 2:
            return String?.none
        default:
            stopped.continuation.finish()
            return nil
        }
    }
    // Ends when the loop stops, or when the time limit cancels the test.
    for await _ in stopped.stream {}
    try #require(checkpointCount == 3)
    // Relaunch without the final checkpoint performed by normal termination.
    flushAllowed.signal()
    await previousLog.persist()

    let relaunched = DiagnosticExporter(
        role: .host, debugLog: RollingDebugLog(directory: cache), now: { start.addingTimeInterval(300) }
    ) { _, _ in
        .currentProcess([
            .init(date: start.addingTimeInterval(300), subsystem: subsystem, category: "Signaling",
                  level: "info", message: "current connection"),
        ])
    }
    let archive: URL = try await withCheckedThrowingContinuation { continuation in
        relaunched.startExport(
            to: directory, version: "1.0", build: "1", sessionStatistics: nil,
            appStatus: [], serverAddress: "localhost"
        ) { continuation.resume(with: $0) }
    }
    let session = try await readArchiveFile("session.txt", in: archive)
    #expect(session == "主机画面会话汇总\n平均编码耗时：6 ms\n")
    let logs = try await readArchiveFile("unified.log", in: archive)
    #expect(logs.components(separatedBy: "prior connection").count == 2)
    #expect(logs.contains("current connection"))
    #expect(!logs.contains("expired since relaunch"))
    #expect(!logs.contains("fake-secret"))
}

@Test @MainActor func maskingSecretFieldsLeavesVersionsStatisticsAndInputIDsIntact() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let log = RollingDebugLog(directory: directory.appending(path: "cache"), now: { now })
    log.record("sendInput type=mouseDown eventID=10 accepted=true")
    let exporter = DiagnosticExporter(role: .controller, debugLog: log, now: { now }) { subsystem, _ in
        .currentProcess([
            .init(date: now, subsystem: subsystem, category: "input", level: "debug", message: "inputEcho eventID=10"),
            .init(date: now, subsystem: subsystem, category: "Signaling", level: "info", message: "accessKey=0"),
        ])
    }
    let statistics = "输入回显 RTT：10 ms\n丢包：0"
    let archive: URL = try await withCheckedThrowingContinuation { continuation in
        exporter.startExport(
            to: directory, version: "0.1.0", build: "10", sessionStatistics: statistics,
            appStatus: [], serverAddress: "https://127.0.0.1:9000"
        ) { continuation.resume(with: $0) }
    }
    let metadata = try await readArchiveFile("app.txt", in: archive)
    #expect(metadata.contains("App 版本：0.1.0\n"))
    #expect(metadata.contains("构建号：10\n"))
    #expect(metadata.contains("协议版本：2\n"))
    #expect(metadata.contains("Go 服务地址：https://127.0.0.1:9000\n"))
    let session = try await readArchiveFile("session.txt", in: archive)
    #expect(session == statistics + "\n")
    let unified = try await readArchiveFile("unified.log", in: archive)
    #expect(unified.contains("inputEcho eventID=10"))
    #expect(!unified.contains("accessKey=0"))
    let debug = try await readArchiveFile("debug-input.log", in: archive)
    #expect(debug.contains("mouseDown eventID=10"))
}

private func readArchiveFile(_ name: String, in archive: URL) async throws -> String {
    try await Task.detached {
        let unzip = Process()
        let stdout = Pipe()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", archive.path, name]
        unzip.standardOutput = stdout
        try unzip.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()
        try #require(unzip.terminationStatus == 0)
        return String(decoding: output, as: UTF8.self)
    }.value
}

@Test @MainActor func failedExportDoesNotPresentAnErrorWhileQuitting() async {
    let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let exporter = DiagnosticExporter(role: .host, debugLog: RollingDebugLog(directory: cache)) { _, _ in .system([]) }
    var errorPresented = false
    exporter.startExport(
        to: cache.appending(path: "missing-desktop"), version: "1.0", build: "1",
        sessionStatistics: nil, appStatus: [], serverAddress: "localhost"
    ) { result in
        if case .failure = result { errorPresented = true }
    }
    await exporter.finishPendingWork()
    #expect(!errorPresented)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func periodicCheckpointReadsIncrementallyAndRetainsEarlierEntries() async throws {
    let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let start = Date(timeIntervalSince1970: 1_750_000_000)
    let time = Mutex(start)
    let requests = Mutex<[Date]>([])
    let exporter = DiagnosticExporter(
        role: .host, debugLog: RollingDebugLog(directory: cache),
        now: { time.withLock { $0 } }, checkpointInterval: .milliseconds(10)
    ) { subsystem, since in
        let attempt = requests.withLock {
            $0.append(since)
            return $0.count
        }
        if attempt == 3 { throw CocoaError(.fileReadUnknown) }
        let current = time.withLock { $0 }
        return .system([
            (-1_750.0, "expired connection", "info"),
            (-120.0, "earlier connection", "info"),
            (-1.0, "overlapping connection", "info"),
            (20.0, "new connection", "info"),
            (90.0, "connection during failed read", "info"),
            (175.0, "inputEcho eventID=42", "debug"),
        ].compactMap { offset, message, level in
            let date = start.addingTimeInterval(offset)
            guard (since...current).contains(date) else { return nil }
            return DiagnosticLogEntry(date: date, subsystem: subsystem, category: "Signaling",
                                      level: level, message: message)
        })
    }
    let stopped = AsyncStream<Void>.makeStream()
    var checkpointCount = 0
    exporter.startCheckpointing {
        checkpointCount += 1
        switch checkpointCount {
        case 1...4:
            time.withLock { $0 = start.addingTimeInterval(TimeInterval(checkpointCount - 1) * 60) }
            return .some(nil)
        default:
            stopped.continuation.finish()
            return nil
        }
    }
    for await _ in stopped.stream {}

    let since = requests.withLock { $0 }
    try #require(since.count == 4)
    #expect(since[0] == start.addingTimeInterval(-1_800))
    #expect(since[1] > since[0])
    #expect(since[1] > start.addingTimeInterval(-120))
    #expect(since[1] <= start.addingTimeInterval(-1))
    #expect(since[3] == since[2])

    let checkpoint = cache.appending(path: DiagnosticExporter.checkpointFileName)
    let saved = try String(contentsOf: checkpoint, encoding: .utf8)
    #expect(saved.contains("earlier connection"))
    #expect(saved.components(separatedBy: "overlapping connection").count == 2)
    #expect(saved.contains("new connection"))
    #expect(saved.contains("connection during failed read"))
    #expect(!saved.contains("expired connection"))
    #expect(!saved.contains("inputEcho"))

    let archive: URL = try await withCheckedThrowingContinuation { continuation in
        exporter.startExport(
            to: cache, version: "1.0", build: "1", sessionStatistics: nil,
            appStatus: [], serverAddress: "localhost"
        ) { continuation.resume(with: $0) }
    }
    #expect(requests.withLock { $0.last } == start.addingTimeInterval(180 - 1_800))
    let unified = try await readArchiveFile("unified.log", in: archive)
    #expect(unified.contains("earlier connection"))
    #expect(unified.contains("inputEcho eventID=42"))
}

@Test @MainActor func checkpointSkipsRewritingWhenOnlyDebugLogsAreNew() async throws {
    let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let start = Date(timeIntervalSince1970: 1_750_000_000)
    let time = Mutex(start)
    let exporter = DiagnosticExporter(
        role: .host, debugLog: RollingDebugLog(directory: cache), now: { time.withLock { $0 } }
    ) { subsystem, _ in
        .system([
            .init(date: start, subsystem: subsystem, category: "Signaling", level: "info", message: "app started"),
            .init(date: start.addingTimeInterval(30), subsystem: subsystem, category: "input", level: "debug",
                  message: "inputEcho eventID=42"),
        ])
    }
    await exporter.finishPendingWork()
    let manager = FileManager.default
    let checkpoint = cache.appending(path: DiagnosticExporter.checkpointFileName)
    try manager.setAttributes([.modificationDate: start], ofItemAtPath: checkpoint.path)

    time.withLock { $0 = start.addingTimeInterval(60) }
    await exporter.finishPendingWork()

    let attributes = try manager.attributesOfItem(atPath: checkpoint.path)
    #expect(attributes[.modificationDate] as? Date == start)
    let saved = try String(contentsOf: checkpoint, encoding: .utf8)
    #expect(saved.contains("app started"))
    #expect(!saved.contains("inputEcho"))
}

@Test @MainActor func checkpointKeepsReadProgressWhenWritingFails() async throws {
    let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let checkpoint = cache.appending(path: DiagnosticExporter.checkpointFileName)
    let manager = FileManager.default
    // A directory at the checkpoint path makes the first atomic file replacement fail.
    try manager.createDirectory(at: checkpoint, withIntermediateDirectories: true)
    let start = Date(timeIntervalSince1970: 1_750_000_000)
    let time = Mutex(start)
    let requests = Mutex<[Date]>([])
    let exporter = DiagnosticExporter(
        role: .host, debugLog: RollingDebugLog(directory: cache), now: { time.withLock { $0 } }
    ) { subsystem, since in
        requests.withLock { $0.append(since) }
        let earlier = start.addingTimeInterval(-120)
        guard earlier >= since else { return .system([]) }
        return .system([
            .init(date: earlier, subsystem: subsystem, category: "Signaling", level: "info", message: "app started"),
        ])
    }
    await exporter.finishPendingWork()
    try manager.removeItem(at: checkpoint)

    time.withLock { $0 = start.addingTimeInterval(60) }
    await exporter.finishPendingWork()

    let since = requests.withLock { $0 }
    try #require(since.count == 2)
    #expect(since[1] > start.addingTimeInterval(-120))
    let saved = try String(contentsOf: checkpoint, encoding: .utf8)
    #expect(saved.contains("app started"))
}
