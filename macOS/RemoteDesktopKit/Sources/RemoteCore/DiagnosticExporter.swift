import AppKit
import Foundation
import OSLog

package struct DiagnosticLogEntry: Codable, Hashable, Sendable {
    let date: Date
    let subsystem: String
    let category: String
    let level: String
    let message: String
}

package enum DiagnosticLogRead: Sendable {
    case system([DiagnosticLogEntry])
    case currentProcess([DiagnosticLogEntry])
}

public final class DiagnosticExporter: Sendable {
    private struct PreviousRun: Codable {
        var sessionStatistics: String?
        var logEntries: [DiagnosticLogEntry] = []
    }

    private let appName: String
    private let subsystem: String
    public let debugLog: RollingDebugLog
    private let now: @Sendable () -> Date
    private let readUnifiedLog: @Sendable (String, Date) throws -> DiagnosticLogRead
    private let savedRunURL: URL
    private let queue = DispatchQueue(label: "diagnostic-export", qos: .utility)
    @MainActor private var pendingExport: Task<Void, Never>?
    @MainActor private var periodicCheckpoint: Task<Void, Never>?
    @MainActor private var isClosing = false

    public convenience init(role: Device.Role) {
        let subsystem = Self.subsystem(for: role)
        let directory = URL.cachesDirectory.appending(path: subsystem).appending(path: "DiagnosticDebugLog")
        self.init(role: role, debugLog: RollingDebugLog(directory: directory), readUnifiedLog: Self.readUnifiedLog)
    }

    package init(
        role: Device.Role, debugLog: RollingDebugLog, now: @escaping @Sendable () -> Date = { .now },
        readUnifiedLog: @escaping @Sendable (String, Date) throws -> DiagnosticLogRead
    ) {
        appName = role == .host ? "主机" : "控制端"
        subsystem = Self.subsystem(for: role)
        self.debugLog = debugLog
        savedRunURL = debugLog.directory.appending(path: "previous-run.json")
        self.now = now
        self.readUnifiedLog = readUnifiedLog
    }

    @MainActor public func exportToDesktop(
        sessionStatistics: String?, permissions: [String], serverAddress: String, accessKey: String
    ) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        startExport(to: nil, version: version, build: build, sessionStatistics: sessionStatistics,
                    permissions: permissions, serverAddress: serverAddress, accessKey: accessKey) { result in
            switch result {
            case .success(let archive):
                NSWorkspace.shared.activateFileViewerSelecting([archive])
            case .failure:
                let alert = NSAlert()
                alert.messageText = "无法导出诊断信息"
                alert.informativeText = "请确认桌面可写，然后重试。"
                NSApp.activate()
                alert.runModal()
            }
        }
    }

    @MainActor package func startExport(
        to directory: URL?, version: String, build: String, sessionStatistics: String?,
        permissions: [String], serverAddress: String, accessKey: String,
        completion: @escaping @MainActor (Result<URL, any Error>) -> Void
    ) {
        guard !isClosing, pendingExport == nil else { return }
        pendingExport = Task {
            defer { pendingExport = nil }
            do {
                completion(.success(try await writeArchive(
                    to: directory, version: version, build: build, sessionStatistics: sessionStatistics,
                    permissions: permissions, serverAddress: serverAddress, accessKey: accessKey
                )))
            } catch {
                if !isClosing { completion(.failure(error)) }
            }
        }
    }

    @MainActor public func startCheckpointing(
        snapshot: @escaping @MainActor () -> (sessionStatistics: String?, accessKey: String)?
    ) {
        guard !isClosing, periodicCheckpoint == nil else { return }
        periodicCheckpoint = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self, let snapshot = snapshot() else { return }
                await self.checkpoint(sessionStatistics: snapshot.sessionStatistics, accessKey: snapshot.accessKey)
            }
        }
    }

    @MainActor public func startClosing() {
        isClosing = true
        periodicCheckpoint?.cancel()
    }

    @MainActor public func finishPendingWork(sessionStatistics: String? = nil, accessKey: String = "") async {
        startClosing()
        await periodicCheckpoint?.value
        await pendingExport?.value
        await debugLog.persist()
        await checkpoint(sessionStatistics: sessionStatistics, accessKey: accessKey)
    }

    package func checkpoint(sessionStatistics: String?, accessKey: String) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.savePreviousRun(sessionStatistics: sessionStatistics, accessKey: accessKey)
                continuation.resume()
            }
        }
    }

    package func writeArchive(
        to directory: URL?, version: String, build: String, sessionStatistics: String?,
        permissions: [String], serverAddress: String, accessKey: String
    ) async throws -> URL {
        let debug = try? await debugLog.snapshot()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let date = self.now()
                    let savedRun = self.previousRun()
                    let logs = self.recentLogs(through: date, saved: savedRun.logEntries, accessKey: accessKey)
                    let metadata = [
                        "App：\(self.appName)",
                        "App 版本：\(version)",
                        "构建号：\(build)",
                        "协议版本：\(SignalingMessage.currentProtocolVersion)",
                        "macOS：\(ProcessInfo.processInfo.operatingSystemVersionString)",
                        "机型：\(Self.hardwareModel())",
                        "Go 服务地址：\(Self.serverOrigin(serverAddress) ?? "未知")",
                    ] + permissions
                    let files = [
                        "app.txt": Self.sanitizeLines(metadata.joined(separator: "\n") + "\n", accessKey: accessKey),
                        "session.txt": Self.sanitizeLines(
                            (sessionStatistics ?? savedRun.sessionStatistics ?? "暂无会话统计。") + "\n", accessKey: accessKey
                        ),
                        "unified.log": logs.note + logs.entries.map {
                            "\($0.date.ISO8601Format()) \($0.level) \($0.category) \($0.message)\n"
                        }.joined(),
                        "debug-input.log": Self.sanitizeLines(
                            debug.map { String(decoding: $0, as: UTF8.self) } ?? "无法读取本地输入日志。\n",
                            accessKey: accessKey
                        ),
                    ]
                    let timestamp = date.ISO8601Format().replacingOccurrences(of: ":", with: "-")
                        .replacingOccurrences(of: "T", with: "_")
                    return try Self.zip(
                        files, to: directory ?? .desktopDirectory,
                        name: "\(self.appName)-\(version)-\(timestamp)"
                    )
                })
            }
        }
    }

    private static func subsystem(for role: Device.Role) -> String {
        "com.dkeepersun.macdesktop.\(role.rawValue)"
    }

    private func previousRun() -> PreviousRun {
        (try? JSONDecoder().decode(PreviousRun.self, from: Data(contentsOf: savedRunURL))) ?? PreviousRun()
    }

    private func savePreviousRun(sessionStatistics: String?, accessKey: String) {
        var savedRun = previousRun()
        if let sessionStatistics {
            savedRun.sessionStatistics = Self.sanitizeLines(sessionStatistics, accessKey: accessKey)
        }
        let logs = recentLogs(through: now(), saved: savedRun.logEntries, accessKey: accessKey)
        // Input debug messages are kept in the rolling log even if the app cannot exit cleanly.
        savedRun.logEntries = logs.entries.filter { $0.level != "debug" }
        guard let data = try? JSONEncoder().encode(savedRun) else { return }
        try? data.write(to: savedRunURL, options: .atomic)
    }

    private func recentLogs(
        through date: Date, saved: [DiagnosticLogEntry], accessKey: String
    ) -> (note: String, entries: [DiagnosticLogEntry]) {
        let since = date.addingTimeInterval(-RollingDebugLog.retention)
        let note: String
        let entries: [DiagnosticLogEntry]
        switch try? readUnifiedLog(subsystem, since) {
        case .system(let systemEntries):
            note = ""
            entries = saved + systemEntries
        case .currentProcess(let processEntries):
            note = "macOS 统一日志仅能读取当前进程。以下包含先前保存的记录。\n"
            entries = saved + processEntries
        case nil:
            note = "无法读取 macOS 统一日志。以下为先前保存的记录。\n"
            entries = saved
        }
        var seen: Set<DiagnosticLogEntry> = []
        return (note, entries.compactMap { entry in
            guard entry.subsystem == subsystem, (since...date).contains(entry.date),
                  let category = Self.sanitize(entry.category, accessKey: accessKey),
                  let message = Self.sanitize(entry.message, accessKey: accessKey)
            else { return nil }
            let sanitized = DiagnosticLogEntry(date: entry.date, subsystem: subsystem, category: category,
                                               level: entry.level, message: message)
            return seen.insert(sanitized).inserted ? sanitized : nil
        }.sorted { $0.date < $1.date })
    }

    private static func readUnifiedLog(subsystem: String, since: Date) throws -> DiagnosticLogRead {
        func entries(in store: OSLogStore) throws -> [DiagnosticLogEntry] {
            let predicate = NSPredicate(format: "subsystem == %@", subsystem)
            return try store.getEntries(at: store.position(date: since), matching: predicate).compactMap { entry in
                guard let log = entry as? OSLogEntryLog, log.date >= since, log.subsystem == subsystem else { return nil }
                let level = switch log.level {
                case .debug: "debug"
                case .info: "info"
                case .notice: "notice"
                case .error: "error"
                case .fault: "fault"
                default: "default"
                }
                return DiagnosticLogEntry(date: log.date, subsystem: log.subsystem, category: log.category,
                                          level: level, message: log.composedMessage)
            }
        }
        do { return try .system(entries(in: .local())) }
        catch { return try .currentProcess(entries(in: OSLogStore(scope: .currentProcessIdentifier))) }
    }

    private static let sensitiveFields = try! NSRegularExpression(
        pattern: #"(?i)(?:(?:access[ _-]*key|api[ _-]*key|(?:device[ _-]*)?credential|password|token|authorization|访问密钥|设备凭证|密码)["']?\s*[:：=]|\bbearer\s+|://[^/\s@]+@)"#
    )

    private static func sanitize(_ text: String, accessKey: String) -> String? {
        guard sensitiveFields.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil else { return nil }
        return accessKey.isEmpty ? text : text.replacingOccurrences(of: accessKey, with: "[已隐藏]")
    }

    private static func sanitizeLines(_ text: String, accessKey: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { sanitize(String($0), accessKey: accessKey) }.joined(separator: "\n")
    }

    private static func serverOrigin(_ address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let parsed = URLComponents(string: source), let scheme = parsed.scheme?.lowercased(),
              ["http", "https", "ws", "wss"].contains(scheme), let host = parsed.host, !host.isEmpty
        else { return nil }

        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = parsed.port
        return origin.string
    }

    private static func hardwareModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return "未知" }
        var model = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &model, &size, nil, 0) == 0 else { return "未知" }
        return String(decoding: model.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func zip(_ files: [String: String], to directory: URL, name: String) throws -> URL {
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appending(path: "diagnostics-\(UUID())")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }

        for (file, text) in files {
            try text.write(to: staging.appending(path: file), atomically: false, encoding: .utf8)
        }

        let temporaryArchive = staging.appending(path: "diagnostics.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = staging
        process.arguments = ["-q", "-X", temporaryArchive.path] + files.keys.sorted()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }

        var destination = directory.appending(path: "\(name).zip")
        var copy = 1
        while manager.fileExists(atPath: destination.path) {
            copy += 1
            destination = directory.appending(path: "\(name)-\(copy).zip")
        }
        try manager.moveItem(at: temporaryArchive, to: destination)
        return destination
    }
}
