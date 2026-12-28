import AppKit
import Foundation
import OSLog
import Synchronization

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

    fileprivate var entries: [DiagnosticLogEntry] {
        switch self {
        case .system(let entries), .currentProcess(let entries): entries
        }
    }
}

public final class DiagnosticExporter: Sendable {
    private struct SavedDiagnostics: Codable, Equatable, Sendable {
        var sessionStatistics: String?
        var logEntries: [DiagnosticLogEntry] = []
    }

    private struct Checkpoint: Sendable {
        let diagnostics: SavedDiagnostics
        let readThrough: Date?
        let persisted: SavedDiagnostics?
    }

    private let appName: String
    private let subsystem: String
    public let debugLog: RollingDebugLog
    private let now: @Sendable () -> Date
    private let readUnifiedLog: @Sendable (String, Date) throws -> DiagnosticLogRead
    private let checkpointURL: URL
    private let checkpointInterval: Duration
    private let queue = DispatchQueue(label: "diagnostic-export", qos: .utility)
    private let lastCheckpoint = Mutex<Checkpoint?>(nil)
    @MainActor private var pendingExport: Task<Void, Never>?
    @MainActor private var periodicCheckpoint: Task<Void, Never>?
    @MainActor private var isClosing = false

    public convenience init(role: Device.Role) {
        self.init(role: role, debugLog: RollingDebugLog(directory: Self.debugLogDirectory(for: role)),
                  readUnifiedLog: Self.readUnifiedLog)
    }

    /// Where the app keeps its debug input log and the checkpoint of its previous run, in its caches folder.
    package static func debugLogDirectory(for role: Device.Role) -> URL {
        URL.cachesDirectory.appending(path: subsystem(for: role)).appending(path: "DiagnosticDebugLog")
    }

    /// The checkpoint the next launch reads after an abnormal exit.
    package static let checkpointFileName = "previous-run.json"
    private static let checkpointOverlap: TimeInterval = 5

    package init(
        role: Device.Role, debugLog: RollingDebugLog, now: @escaping @Sendable () -> Date = { .now },
        checkpointInterval: Duration = .seconds(60),
        readUnifiedLog: @escaping @Sendable (String, Date) throws -> DiagnosticLogRead
    ) {
        appName = role == .host ? "主机" : "控制端"
        subsystem = Self.subsystem(for: role)
        self.debugLog = debugLog
        checkpointURL = debugLog.directory.appending(path: Self.checkpointFileName)
        self.now = now
        self.checkpointInterval = checkpointInterval
        self.readUnifiedLog = readUnifiedLog
    }

    /// `appStatus` are the lines about the app itself that `app.txt` holds after the version and the machine: its
    /// permissions, and settings or switches worth knowing, such as the controller's `ForceTURNRelay` (DKS-601).
    @MainActor public func exportToDesktop(
        sessionStatistics: String?, appStatus: [String], serverAddress: String
    ) {
        let version = SignalingMessage.appVersion ?? "未知"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        startExport(to: nil, version: version, build: build, sessionStatistics: sessionStatistics,
                    appStatus: appStatus, serverAddress: serverAddress) { result in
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
        appStatus: [String], serverAddress: String,
        completion: @escaping @MainActor (Result<URL, any Error>) -> Void
    ) {
        guard !isClosing, pendingExport == nil else { return }
        pendingExport = Task {
            defer { pendingExport = nil }
            do {
                completion(.success(try await writeArchive(
                    to: directory, version: version, build: build, sessionStatistics: sessionStatistics,
                    appStatus: appStatus, serverAddress: serverAddress
                )))
            } catch {
                if !isClosing { completion(.failure(error)) }
            }
        }
    }

    /// `sessionStatistics` returns the current session statistics, or `nil` to stop checkpointing.
    @MainActor public func startCheckpointing(sessionStatistics: @escaping @MainActor () -> String??) {
        guard !isClosing, periodicCheckpoint == nil else { return }
        periodicCheckpoint = Task { [weak self, checkpointInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: checkpointInterval) } catch { return }
                guard let self, let statistics = sessionStatistics() else { return }
                await self.checkpoint(sessionStatistics: statistics)
            }
        }
    }

    @MainActor public func startClosing() {
        isClosing = true
        periodicCheckpoint?.cancel()
    }

    @MainActor public func finishPendingWork(sessionStatistics: String? = nil) async {
        startClosing()
        await periodicCheckpoint?.value
        await pendingExport?.value
        await debugLog.persist()
        await checkpoint(sessionStatistics: sessionStatistics)
    }

    private func checkpoint(sessionStatistics: String?) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.saveCheckpoint(sessionStatistics: sessionStatistics)
                continuation.resume()
            }
        }
    }

    private func writeArchive(
        to directory: URL?, version: String, build: String, sessionStatistics: String?,
        appStatus: [String], serverAddress: String
    ) async throws -> URL {
        let debug = try? await debugLog.snapshot()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let date = self.now()
                    let saved = self.lastCheckpoint.withLock { $0?.diagnostics }
                        ?? self.loadCheckpoint() ?? SavedDiagnostics()
                    let logs = self.recentLogs(through: date, saved: saved.logEntries)
                    let metadata = [
                        "App：\(self.appName)",
                        "App 版本：\(version)",
                        "构建号：\(build)",
                        "协议版本：\(SignalingMessage.currentProtocolVersion)",
                        "macOS：\(ProcessInfo.processInfo.operatingSystemVersionString)",
                        "机型：\(Self.hardwareModel())",
                        "Go 服务地址：\(Self.serverOrigin(serverAddress) ?? "未知")",
                        "异常退出后，从上次运行恢复的诊断数据最多可能缺少退出前约 1 分钟的记录。",
                    ] + appStatus
                    let files = [
                        "app.txt": Self.sanitizeLines(metadata.joined(separator: "\n") + "\n"),
                        "session.txt": Self.sanitizeLines(
                            (sessionStatistics ?? saved.sessionStatistics ?? "暂无会话统计。") + "\n"
                        ),
                        "unified.log": logs.note + logs.entries.map {
                            "\($0.date.ISO8601Format()) \($0.level) \($0.category) \($0.message)\n"
                        }.joined(),
                        "debug-input.log": Self.sanitizeLines(
                            debug.map { String(decoding: $0, as: UTF8.self) } ?? "无法读取本地输入日志。\n"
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

    private func loadCheckpoint() -> SavedDiagnostics? {
        try? JSONDecoder().decode(SavedDiagnostics.self, from: Data(contentsOf: checkpointURL))
    }

    private func saveCheckpoint(sessionStatistics: String?) {
        let previous = lastCheckpoint.withLock { $0 }
        var persisted = previous == nil ? loadCheckpoint() : previous?.persisted
        var saved = previous?.diagnostics ?? persisted ?? SavedDiagnostics()
        if let sessionStatistics {
            saved.sessionStatistics = Self.sanitizeLines(sessionStatistics)
        }

        let date = now()
        let cutoff = date.addingTimeInterval(-RollingDebugLog.retention)
        let window = cutoff...date
        let since = if let readThrough = previous?.readThrough, readThrough < date {
            max(cutoff, readThrough.addingTimeInterval(-Self.checkpointOverlap))
        } else {
            cutoff
        }
        let read = try? readUnifiedLog(subsystem, since)
        let retained = if let previous {
            previous.diagnostics.logEntries.filter { window.contains($0.date) }
        } else {
            Self.mergeEntries(sanitizedEntries(saved.logEntries, within: window, includingDebug: false), into: [])
        }
        // The rolling log already preserves debug input after an abnormal exit.
        let newEntries = sanitizedEntries(read?.entries ?? [], within: since...date, includingDebug: false)
        saved.logEntries = Self.mergeEntries(newEntries, into: retained)

        do {
            let manager = FileManager.default
            if saved != persisted || !manager.fileExists(atPath: checkpointURL.path) {
                try manager.createDirectory(
                    at: checkpointURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try JSONEncoder().encode(saved).write(to: checkpointURL, options: .atomic)
                persisted = saved
            }
        } catch {
            let logger = Logger(subsystem: subsystem, category: "Diagnostics")
            let failure = error as NSError
            logger.error("Failed to save diagnostic checkpoint (\(failure.domain, privacy: .public):\(failure.code))")
        }
        lastCheckpoint.withLock {
            $0 = Checkpoint(diagnostics: saved, readThrough: read == nil ? previous?.readThrough : date,
                            persisted: persisted)
        }
    }

    private func recentLogs(
        through date: Date, saved: [DiagnosticLogEntry]
    ) -> (note: String, entries: [DiagnosticLogEntry]) {
        let since = date.addingTimeInterval(-RollingDebugLog.retention)
        let read = try? readUnifiedLog(subsystem, since)
        let note = switch read {
        case .system:
            ""
        case .currentProcess:
            "macOS 统一日志仅能读取当前进程。以下包含先前保存的记录。\n"
        case nil:
            "无法读取 macOS 统一日志。以下为先前保存的记录。\n"
        }
        let sanitized = sanitizedEntries(saved + (read?.entries ?? []), within: since...date, includingDebug: true)
        return (note, Self.mergeEntries(sanitized, into: []))
    }

    private func sanitizedEntries(
        _ entries: [DiagnosticLogEntry], within window: ClosedRange<Date>, includingDebug: Bool
    ) -> [DiagnosticLogEntry] {
        entries.compactMap { entry in
            guard (includingDebug || entry.level != "debug"),
                  entry.subsystem == subsystem, window.contains(entry.date) else { return nil }
            return DiagnosticLogEntry(
                date: entry.date, subsystem: subsystem,
                category: Self.sanitize(entry.category), level: entry.level,
                message: Self.sanitize(entry.message)
            )
        }
    }

    private static func mergeEntries(
        _ entries: [DiagnosticLogEntry], into saved: [DiagnosticLogEntry]
    ) -> [DiagnosticLogEntry] {
        guard !entries.isEmpty else { return saved }
        var seen = Set(saved)
        let additions = entries.filter { seen.insert($0).inserted }
        guard !additions.isEmpty else { return saved }
        return (saved + additions).sorted { $0.date < $1.date }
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

    private static func sanitize(_ text: String) -> String {
        // Mask the whole message when a credential field could span multiple lines.
        sensitiveFields.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil ? text : "[已隐藏]"
    }

    private static func sanitizeLines(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { sanitize(String($0)) }.joined(separator: "\n")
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
