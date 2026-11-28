import Foundation
@testable import RemoteCore
import Synchronization
import Testing

@Test func exportWritesASanitizedZIPWithCurrentAppLogsAndSessionStatistics() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let accessKey = "test-access-key-321"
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
                  message: "received \(accessKey)"),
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
            permissions: ["辅助功能：已开启"],
            serverAddress: "https://user:\(password)@example.test:9443/\(credential)?key=\(accessKey)#fragment",
            accessKey: accessKey
        ) { result = $0 }
        await exporter.finishPendingWork()
        let completed = try #require(result).get()
        var exportedWhileClosing = false
        exporter.startExport(
            to: directory, version: "1.2.3", build: "42", sessionStatistics: nil,
            permissions: [], serverAddress: "localhost", accessKey: accessKey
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
    #expect(metadata.contains("协议版本：0"))
    #expect(metadata.contains("macOS："))
    let model = try #require(metadata.split(separator: "\n").first { $0.hasPrefix("机型：") })
    #expect(model.dropFirst("机型：".count).contains("Mac"))
    #expect(metadata.contains("辅助功能：已开启"))
    #expect(metadata.contains("Go 服务地址：https://example.test:9443\n"))
    #expect(try read("session.txt") == "输入回显 RTT：14 ms\n")
    let unified = try read("unified.log")
    #expect(unified.contains("info Signaling connected"))
    #expect(unified.contains("debug input inputEcho eventID=42"))
    #expect(!unified.contains("other app"))
    #expect(!unified.contains("expired log"))
    #expect(try read("debug-input.log").contains("mouseDown eventID=42"))
    for secret in [accessKey, credential, password] {
        for name in contents { #expect(try !read(name).contains(secret)) }
    }
}

@Test func exportIncludesTheLatestSessionAndRecentLogsAfterRelaunch() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = directory.appending(path: "cache")
    let start = Date(timeIntervalSince1970: 1_750_000_000)
    let subsystem = "com.dkeepersun.macdesktop.host"
    let previous = DiagnosticExporter(role: .host, debugLog: RollingDebugLog(directory: cache), now: { start }) {
        _, _ in .currentProcess([
            .init(date: start, subsystem: subsystem, category: "Signaling", level: "info", message: "prior connection"),
            .init(date: start.addingTimeInterval(-1_600), subsystem: subsystem, category: "input",
                  level: "info", message: "expired since relaunch"),
            .init(date: start, subsystem: subsystem, category: "Signaling", level: "info", message: "credential: fake-secret"),
        ])
    }
    // Simulate the previous process disappearing after a background checkpoint.
    await previous.checkpoint(sessionStatistics: "主机画面会话汇总\n平均编码耗时：6 ms", accessKey: "")
    await previous.checkpoint(sessionStatistics: nil, accessKey: "")

    let relaunched = DiagnosticExporter(
        role: .host, debugLog: RollingDebugLog(directory: cache), now: { start.addingTimeInterval(300) }
    ) { _, _ in
        .currentProcess([
            .init(date: start.addingTimeInterval(300), subsystem: subsystem, category: "Signaling",
                  level: "info", message: "current connection"),
        ])
    }
    let archive = try await relaunched.writeArchive(
        to: directory, version: "1.0", build: "1", sessionStatistics: nil,
        permissions: [], serverAddress: "localhost", accessKey: ""
    )
    func readFromArchive(_ name: String) throws -> String {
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
    }
    #expect(try readFromArchive("session.txt") == "主机画面会话汇总\n平均编码耗时：6 ms\n")
    let logs = try readFromArchive("unified.log")
    #expect(logs.components(separatedBy: "prior connection").count == 2)
    #expect(logs.contains("current connection"))
    #expect(!logs.contains("expired since relaunch"))
    #expect(!logs.contains("fake-secret"))
}

@Test @MainActor func failedExportDoesNotPresentAnErrorWhileQuitting() async {
    let cache = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let exporter = DiagnosticExporter(role: .host, debugLog: RollingDebugLog(directory: cache)) { _, _ in .system([]) }
    var errorPresented = false
    exporter.startExport(
        to: cache.appending(path: "missing-desktop"), version: "1.0", build: "1",
        sessionStatistics: nil, permissions: [], serverAddress: "localhost", accessKey: ""
    ) { result in
        if case .failure = result { errorPresented = true }
    }
    await exporter.finishPendingWork()
    #expect(!errorPresented)
}
