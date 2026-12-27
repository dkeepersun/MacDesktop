import Darwin
import Foundation
import Synchronization

public protocol FileReceivingFolder: Sendable {
    func makeStagingDirectory() throws -> URL
    func publish(_ roots: [StagedFile], from staging: URL) throws -> [URL]
    func discard(_ staging: URL)
    func discardStaleTransfers()
}

public struct StagedFile: Sendable {
    public let url: URL
    public let name: String
    public let isDirectory: Bool
}

public final class LocalReceivingFolder: FileReceivingFolder {
    public let directory: URL
    private let owner: Device.Role
    private let activeStaging = Mutex<[String: StagingDirectoryLease]>([:])

    public init(directory: URL, owner: Device.Role) {
        self.directory = directory
        self.owner = owner
    }

    public static func standard(for owner: Device.Role) -> LocalReceivingFolder {
        LocalReceivingFolder(directory: URL.downloadsDirectory.appendingPathComponent("远程桌面", isDirectory: true),
                             owner: owner)
    }

    public func makeStagingDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try withReceivingFolderLock {
            let name = Self.stagingPrefix(for: owner) + UUID().uuidString
            let staging = directory.appendingPathComponent(name, isDirectory: true)
            guard mkdir(staging.path, 0o700) == 0 else { throw fileSystemError() }
            do {
                let lease = try StagingDirectoryLease(directory: staging, lock: LOCK_EX)
                activeStaging.withLock { $0[name] = lease }
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
            return staging
        }
    }

    public func publish(_ roots: [StagedFile], from staging: URL) throws -> [URL] {
        let published = try roots.map(moveWithoutReplacing)
        // Finder or a sync process can replace a published path. Cleanup is confined to staging.
        try Task.checkCancellation()
        try removeStaging(staging)
        return published
    }

    public func discard(_ staging: URL) {
        try? removeStaging(staging)
    }

    public func discardStaleTransfers() {
        let manager = FileManager.default
        guard let children = try? withReceivingFolderLock({
            try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }) else { return }
        for child in children {
            guard Self.isStagingName(child.lastPathComponent, for: owner),
                  let lease = try? StagingDirectoryLease(directory: child, lock: LOCK_EX | LOCK_NB),
                  lease.matchesPath(child) else { continue }
            withExtendedLifetime(lease) { try? manager.removeItem(at: child) }
        }
    }

    private func withReceivingFolderLock<Result>(_ body: () throws -> Result) throws -> Result {
        // Cleanup must see new staging directories only after their individual locks are held.
        let lease = try StagingDirectoryLease(directory: directory.resolvingSymlinksInPath(), lock: LOCK_EX)
        return try withExtendedLifetime(lease, body)
    }

    private func removeStaging(_ staging: URL) throws {
        let name = staging.lastPathComponent
        guard let lease = activeStaging.withLock({ $0[name] }) else { return }
        defer { _ = activeStaging.withLock { $0.removeValue(forKey: name) } }
        guard lease.matchesPath(staging) else { throw POSIXError(.ENOENT) }
        try FileManager.default.removeItem(at: staging)
    }

    private static func stagingPrefix(for owner: Device.Role) -> String {
        ".远程桌面-传输中-\(owner.rawValue)-"
    }

    private static func isStagingName(_ name: String, for owner: Device.Role) -> Bool {
        let prefix = stagingPrefix(for: owner)
        guard name.hasPrefix(prefix) else { return false }
        let identifier = name.dropFirst(prefix.count)
        return identifier.utf8.count == 36 && UUID(uuidString: String(identifier)) != nil
    }

    private func moveWithoutReplacing(_ item: StagedFile) throws -> URL {
        try placeWithoutReplacing(item.name, isDirectory: item.isDirectory, in: directory) { url in
            // A completed directory must live outside either app's staging namespace.
            let name = url.lastPathComponent
            if item.isDirectory && (Self.isStagingName(name, for: .host) || Self.isStagingName(name, for: .controller)) {
                throw POSIXError(.EEXIST)
            }
            guard renamex_np(item.url.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw fileSystemError() }
            return url
        }
    }
}

private final class StagingDirectoryLease: Sendable {
    private let descriptor: Int32

    init(directory: URL, lock: Int32) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw fileSystemError() }
        guard flock(fd, lock) == 0 else {
            let error = fileSystemError()
            close(fd)
            throw error
        }
        descriptor = fd
    }

    deinit { close(descriptor) }

    func matchesPath(_ url: URL) -> Bool {
        var leased = stat()
        var named = stat()
        return fstat(descriptor, &leased) == 0 && lstat(url.path, &named) == 0 &&
            leased.st_dev == named.st_dev && leased.st_ino == named.st_ino
    }
}

private func placeWithoutReplacing<Result>(
    _ name: String, isDirectory: Bool, in directory: URL, place: (URL) throws -> Result
) throws -> Result {
    var number = 1
    while true {
        try Task.checkCancellation()
        let candidate = numberedName(name, isDirectory: isDirectory, number: number)
        let url = directory.appendingPathComponent(candidate, isDirectory: isDirectory)
        do {
            return try place(url)
        } catch let error as POSIXError where error.code == .EEXIST {
            number += 1
        }
    }
}

private func numberedName(_ original: String, isDirectory: Bool, number: Int) -> String {
    guard number > 1 else { return original }
    let name = original as NSString
    let ext = isDirectory ? "" : name.pathExtension
    let suffix = " (\(number))"
    var extensionSuffix = ext.isEmpty ? "" : ".\(ext)"
    var base = ext.isEmpty ? original : name.deletingPathExtension
    if suffix.utf8.count + extensionSuffix.utf8.count > 255 {
        base = original
        extensionSuffix = ""
    }
    while base.utf8.count + suffix.utf8.count + extensionSuffix.utf8.count > 255, !base.isEmpty {
        base.removeLast()
    }
    return base + suffix + extensionSuffix
}

public struct LargeFileConfirmation: Sendable {
    public let fileName: String
    public let byteCount: Int
    public let fileCount: Int
    /// Files larger than this needed the confirmation.
    public let thresholdBytes: Int
}

public struct FileTransferConfiguration: Sendable {
    public static let defaultConfirmationThresholdBytes = 2 * 1024 * 1024 * 1024

    public let receivingFolder: any FileReceivingFolder
    /// Sending a file larger than this asks for confirmation first.
    public let confirmationThresholdBytes: Int
    let confirm: @MainActor @Sendable (LargeFileConfirmation) async -> Bool

    public init(
        receivingFolder: any FileReceivingFolder,
        confirmationThresholdBytes: Int = defaultConfirmationThresholdBytes,
        confirmLargeFiles: @escaping @MainActor @Sendable (LargeFileConfirmation) async -> Bool = { _ in false }
    ) {
        self.receivingFolder = receivingFolder
        self.confirmationThresholdBytes = max(0, confirmationThresholdBytes)
        confirm = confirmLargeFiles
    }

    package func scheduleStagingCleanup() {
        Task.detached(priority: .utility) { [receivingFolder] in
            receivingFolder.discardStaleTransfers()
        }
    }
}

enum FileTransferFault: Error {
    case invalidContent
    case sourceChanged
}

private func fileSystemError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

struct FileManifest: Sendable {
    struct Entry: Codable, Sendable {
        let root: Int
        let path: [String]
        let byteCount: Int?
        let executable: Bool?

        private enum CodingKeys: String, CodingKey {
            case root, path, byteCount, executable
        }

        init(root: Int, path: [String], byteCount: Int?, executable: Bool?) {
            self.root = root
            self.path = path
            self.byteCount = byteCount
            self.executable = executable
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            root = try values.decode(Int.self, forKey: .root)
            path = try values.decode([String].self, forKey: .path)
            byteCount = try values.decodeIfPresent(Int.self, forKey: .byteCount)
            executable = values.contains(.executable) ? try values.decode(Bool.self, forKey: .executable) : nil
        }

        var name: String { path.last ?? "" }
        var pathKey: [Data] { path.map { Data($0.utf8) } }
    }

    static let maximumManifestBytes = 16 * 1024 * 1024
    static let maximumWireBytes = (Int(UInt32.max) + 1) * TransferChunk.maximumPayloadSize

    let entries: [Entry]

    init(_ data: Data, byteCount: Int) throws {
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil,
              let entries = try? JSONDecoder().decode([Entry].self, from: data), !entries.isEmpty else {
            throw FileTransferFault.invalidContent
        }
        var root = -1
        var directories = Set<[Data]>()
        var seen = Set<[Data]>()
        var remaining = byteCount
        for entry in entries {
            try Task.checkCancellation()
            guard !entry.path.isEmpty, entry.path.allSatisfy(Self.validComponent) else {
                throw FileTransferFault.invalidContent
            }
            let path = entry.pathKey
            if path.count == 1 {
                root += 1
                directories.removeAll()
                seen.removeAll()
            } else {
                guard directories.contains(Array(path.dropLast())) else { throw FileTransferFault.invalidContent }
            }
            guard entry.root == root, seen.insert(path).inserted else { throw FileTransferFault.invalidContent }
            if let size = entry.byteCount {
                guard (0...remaining).contains(size) else { throw FileTransferFault.invalidContent }
                remaining -= size
            } else {
                guard entry.executable == nil else { throw FileTransferFault.invalidContent }
                directories.insert(path)
            }
        }
        guard remaining == 0 else { throw FileTransferFault.invalidContent }
        self.entries = entries
    }

    fileprivate static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.utf8.contains(47)
    }
}

fileprivate struct SourceIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let generation: UInt32

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        generation = info.st_gen
    }
}

private func sourceMetadata(_ descriptor: Int32) throws -> stat {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw fileSystemError() }
    return info
}

private struct SourceFileVersion {
    let inode: ino_t
    let size: off_t
    let modificationTime: timespec

    init(_ info: stat, matching identity: SourceIdentity, size: Int) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size == size, SourceIdentity(info) == identity else {
            throw FileTransferFault.sourceChanged
        }
        inode = info.st_ino
        self.size = info.st_size
        modificationTime = info.st_mtimespec
    }

    func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_ino == inode && info.st_size == size &&
            info.st_mtimespec.tv_sec == modificationTime.tv_sec &&
            info.st_mtimespec.tv_nsec == modificationTime.tv_nsec
    }
}

private final class SourceDirectory {
    private let descriptor: Int32

    private init(_ descriptor: Int32) throws {
        guard descriptor >= 0 else { throw fileSystemError() }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    var identity: SourceIdentity { get throws { try SourceIdentity(sourceMetadata(descriptor)) } }

    static func resolvePath(components: ArraySlice<String>) throws -> [String] {
        let path = "/" + components.joined(separator: "/")
        guard let resolved = Darwin.realpath(path, nil) else {
            let error = fileSystemError()
            guard error.code == .ENAMETOOLONG else { throw error }
            return try resolveLongPath(components: components)
        }
        defer { free(resolved) }
        guard let resolvedPath = String(validatingCString: resolved) else { throw FileTransferFault.sourceChanged }
        return pathComponents(resolvedPath)
    }

    private static func pathComponents(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func resolveLongPath(components: ArraySlice<String>) throws -> [String] {
        // Relative operations on a directory descriptor can resolve links past realpath's length limit.
        let root = try open(components: [])
        var directory = root
        var resolved: [String] = []
        var remaining = Array(components.reversed())
        var remainingLinks = MAXSYMLINKS
        while let component = remaining.popLast() {
            try Task.checkCancellation()
            if component == "." { continue }
            if component == ".." {
                if !resolved.isEmpty {
                    resolved.removeLast()
                    directory = try open(components: resolved)
                }
                continue
            }
            let info = try directory.metadata(for: component)
            if info.st_mode & S_IFMT == S_IFLNK {
                guard remainingLinks > 0 else { throw POSIXError(.ELOOP) }
                remainingLinks -= 1
                let target = try directory.linkTarget(component)
                if target.utf8.first == UInt8(ascii: "/") {
                    resolved.removeAll()
                    directory = root
                }
                remaining.append(contentsOf: pathComponents(target).reversed())
            } else {
                directory = try directory.openDirectory(component, matching: SourceIdentity(info))
                resolved.append(component)
            }
        }
        return resolved
    }

    private func linkTarget(_ name: String) throws -> String {
        let capacity = Int(PATH_MAX) + 1
        var target = [CChar](repeating: 0, count: capacity)
        let length = readlinkat(descriptor, name, &target, capacity)
        guard length >= 0 else { throw fileSystemError() }
        guard length < capacity else { throw POSIXError(.ENAMETOOLONG) }
        guard let path = target.withUnsafeBytes({ String(validating: $0.prefix(length), as: UTF8.self) }) else {
            throw FileTransferFault.sourceChanged
        }
        return path
    }

    // Open absolute parents one component at a time. O_NOFOLLOW only protects the last component.
    static func open(components: [String]) throws -> SourceDirectory {
        var directory = try SourceDirectory(Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        for component in components {
            try Task.checkCancellation()
            let info = try directory.metadata(for: component)
            if info.st_mode & S_IFMT == S_IFLNK { throw POSIXError(.ELOOP) }
            directory = try directory.openDirectory(component, matching: SourceIdentity(info))
        }
        return directory
    }

    static func openForMetadata(components: [String]) throws -> SourceDirectory {
        // Access for searching suffices to look up the current file without listing any directory.
        var directory = try SourceDirectory(Darwin.open("/", O_EXEC | O_DIRECTORY | O_CLOEXEC))
        for component in components {
            try Task.checkCancellation()
            directory = try directory.openDirectory(component, access: O_EXEC)
        }
        return directory
    }

    func metadata(for name: String) throws -> stat {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw fileSystemError() }
        return info
    }

    func openDirectory(_ name: String, matching identity: SourceIdentity) throws -> SourceDirectory {
        let directory = try openDirectory(name, access: O_RDONLY)
        guard try directory.identity == identity else { throw FileTransferFault.sourceChanged }
        return directory
    }

    private func openDirectory(_ name: String, access: Int32) throws -> SourceDirectory {
        try SourceDirectory(openat(descriptor, name, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    func names() throws -> [String] {
        let iterator = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard iterator >= 0 else { throw fileSystemError() }
        guard let stream = fdopendir(iterator) else {
            let error = fileSystemError()
            close(iterator)
            throw error
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw fileSystemError() }
                return names.sorted()
            }
            let length = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: &entry.pointee.d_name, {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }) else { throw FileTransferFault.sourceChanged }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    func openFile(_ name: String) throws -> FileHandle {
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw fileSystemError() }
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }
}

struct FileSelection: Sendable {
    fileprivate struct Root: Sendable {
        let parentComponents: [String]
        let parentIdentity: SourceIdentity
    }

    fileprivate struct SourceEntry: Sendable {
        let manifest: FileManifest.Entry
        let identity: SourceIdentity
        let ancestors: [SourceIdentity]
    }

    let manifest: Data
    fileprivate let entries: [SourceEntry]
    fileprivate let roots: [Root]
    let byteCount: Int
    let skippedLinks: Int
    let confirmation: LargeFileConfirmation?
    var firstName: String? { entries.first?.manifest.name }

    init(urls: [URL], confirmationThreshold: Int = FileTransferConfiguration.defaultConfirmationThresholdBytes) throws {
        var entries: [SourceEntry] = []
        var manifest = Data([0x5B])
        let encoder = JSONEncoder()
        var roots: [Root] = []
        var total = 0
        var links = 0
        var largeFileCount = 0
        var largest: FileManifest.Entry?

        func scan(in parent: SourceDirectory, root: Int, path: [String], ancestors: [SourceIdentity]) throws {
            try Task.checkCancellation()
            guard let name = path.last else { throw FileTransferFault.sourceChanged }
            let info = try parent.metadata(for: name)
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK {
                links += 1
                return
            }
            guard type == S_IFREG || type == S_IFDIR else { throw FileTransferFault.sourceChanged }
            let identity = SourceIdentity(info)
            let size = type == S_IFREG ? Int(info.st_size) : nil
            let executable = size != nil && info.st_mode & S_IXUSR != 0 ? true : nil
            let entry = FileManifest.Entry(root: root, path: path, byteCount: size, executable: executable)
            let encoded = try encoder.encode(entry)
            guard encoded.count <= FileManifest.maximumManifestBytes - manifest.count - 2 else {
                throw FileTransferFault.sourceChanged
            }
            if !entries.isEmpty { manifest.append(0x2C) }
            manifest.append(encoded)
            entries.append(SourceEntry(manifest: entry, identity: identity, ancestors: ancestors))
            if let size {
                guard (0...(FileManifest.maximumWireBytes - total)).contains(size) else {
                    throw FileTransferFault.sourceChanged
                }
                total += size
                if size > confirmationThreshold {
                    largeFileCount += 1
                    if size > (largest?.byteCount ?? 0) { largest = entry }
                }
            } else {
                let directory = try parent.openDirectory(name, matching: identity)
                for child in try directory.names() {
                    try scan(in: directory, root: root, path: path + [child], ancestors: ancestors + [identity])
                }
            }
        }

        for url in urls {
            try Task.checkCancellation()
            let path = url.path
            let components = path.split(separator: "/").map(String.init)
            guard url.isFileURL, path.hasPrefix("/"), let name = components.last,
                  components.allSatisfy(FileManifest.validComponent) else {
                throw FileTransferFault.sourceChanged
            }
            // Resolve the parent once. The reader reopens this path without following links.
            let parentComponents = try SourceDirectory.resolvePath(components: components.dropLast())
            let parent = try SourceDirectory.open(components: parentComponents)
            let previous = entries.count
            try scan(in: parent, root: roots.count, path: [name], ancestors: [])
            if entries.count > previous {
                roots.append(Root(parentComponents: parentComponents, parentIdentity: try parent.identity))
            }
        }
        manifest.append(0x5D)
        guard manifest.count <= FileManifest.maximumWireBytes - total else {
            throw FileTransferFault.sourceChanged
        }
        self.manifest = manifest
        self.entries = entries
        self.roots = roots
        byteCount = total
        skippedLinks = links
        confirmation = largest.map {
            LargeFileConfirmation(fileName: $0.name, byteCount: $0.byteCount ?? 0, fileCount: largeFileCount,
                                  thresholdBytes: confirmationThreshold)
        }
    }
}

actor FileTransferReader {
    struct Batch: Sendable {
        let packets: [Data]
        let fileName: String
        let fileBytes: Int
    }

    private typealias SourceCheck = (entryIndex: Int, version: SourceFileVersion)

    private let selection: FileSelection
    private var manifestOffset = 0
    private var entryIndex = 0
    private var file: (handle: FileHandle, check: SourceCheck)?
    private var pendingSourceChecks: [SourceCheck] = []
    private var remainingInFile = 0
    private var fileBytes = 0
    private var currentName: String

    init(selection: FileSelection) {
        self.selection = selection
        currentName = selection.firstName ?? ""
    }

    func readBatch(id: UUID, startingAt sequence: Int, limit: Int) throws -> Batch? {
        // The previous batch has been acknowledged. Verify files whose last bytes it sent.
        for check in pendingSourceChecks {
            try Task.checkCancellation()
            try verifySource(check)
        }
        pendingSourceChecks.removeAll(keepingCapacity: true)
        let wireBytes = selection.manifest.count + selection.byteCount
        var offset = manifestOffset + fileBytes
        guard offset < wireBytes else { return nil }
        var packets: [Data] = []
        while packets.count < limit, offset < wireBytes {
            try Task.checkCancellation()
            let length = min(TransferChunk.maximumPayloadSize, wireBytes - offset)
            let payload = try read(length)
            let chunk = TransferChunk(kind: .file, id: id, sequence: UInt32(sequence + packets.count), payload: payload)
            packets.append(chunk.encode())
            offset += length
        }
        // Check trailing empty files along with the files completed by this batch.
        if offset == wireBytes { try advanceToNextNonemptyFile() }
        return Batch(packets: packets, fileName: currentName, fileBytes: fileBytes)
    }

    private func read(_ length: Int) throws -> Data {
        let manifestEnd = min(manifestOffset + length, selection.manifest.count)
        var data = selection.manifest.subdata(in: manifestOffset..<manifestEnd)
        manifestOffset = manifestEnd
        while data.count < length {
            try Task.checkCancellation()
            if remainingInFile == 0 { try advanceToNextNonemptyFile() }
            let requested = min(remainingInFile, length - data.count)
            guard let file, let bytes = try file.handle.read(upToCount: requested), !bytes.isEmpty else {
                throw FileTransferFault.sourceChanged
            }
            data.append(bytes)
            fileBytes += bytes.count
            remainingInFile -= bytes.count
            if remainingInFile == 0 {
                try file.handle.close()
                pendingSourceChecks.append(file.check)
                self.file = nil
            }
        }
        return data
    }

    private func advanceToNextNonemptyFile() throws {
        while entryIndex < selection.entries.count {
            let index = entryIndex
            let source = selection.entries[index]
            let entry = source.manifest
            entryIndex += 1
            try Task.checkCancellation()
            guard let size = entry.byteCount else { continue }
            let directory = try sourceDirectory(for: source)
            let handle = size == 0 ? nil : try directory.openFile(entry.name)
            let info = if let handle {
                try sourceMetadata(handle.fileDescriptor)
            } else {
                try directory.metadata(for: entry.name)
            }
            let version = try SourceFileVersion(info, matching: source.identity, size: size)
            let check = (index, version)
            guard let handle else {
                pendingSourceChecks.append(check)
                continue
            }
            file = (handle, check)
            remainingInFile = size
            currentName = entry.name
            return
        }
    }

    private func verifySource(_ check: SourceCheck) throws {
        let source = selection.entries[check.entryIndex]
        let root = selection.roots[source.manifest.root]
        do {
            let components = root.parentComponents + source.manifest.path.dropLast()
            let directory = try SourceDirectory.openForMetadata(components: components)
            guard try check.version.matches(directory.metadata(for: source.manifest.name)) else {
                throw FileTransferFault.sourceChanged
            }
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR || error.code == .ELOOP {
            throw FileTransferFault.sourceChanged
        }
    }

    private func sourceDirectory(for source: FileSelection.SourceEntry) throws -> SourceDirectory {
        let root = selection.roots[source.manifest.root]
        var directory = try SourceDirectory.open(components: root.parentComponents)
        guard try directory.identity == root.parentIdentity else { throw FileTransferFault.sourceChanged }
        for (component, identity) in zip(source.manifest.path.dropLast(), source.ancestors) {
            directory = try directory.openDirectory(component, matching: identity)
        }
        return directory
    }
}

actor FileTransferWriter {
    struct Progress: Sendable {
        let fileName: String?
        let fileBytes: Int
    }

    private let folder: any FileReceivingFolder
    private let manifestByteCount: Int
    private let byteCount: Int
    private var manifestData = Data()
    private var manifest: FileManifest?
    private var staging: URL?
    private var roots: [StagedFile] = []
    private var directories: [[Data]: URL] = [:]
    private var entryIndex = 0
    private var handle: FileHandle?
    private var remainingInFile = 0
    private var fileName: String?
    private var fileBytes = 0
    private var discarded = false

    init(folder: any FileReceivingFolder, manifestByteCount: Int, byteCount: Int) {
        self.folder = folder
        self.manifestByteCount = manifestByteCount
        self.byteCount = byteCount
    }

    deinit {
        if let staging { folder.discard(staging) }
    }

    func append(_ payloads: [Data]) throws -> Progress {
        guard !discarded else { throw CancellationError() }
        for payload in payloads {
            try Task.checkCancellation()
            try append(payload)
        }
        return Progress(fileName: fileName, fileBytes: fileBytes)
    }

    func publish() throws -> [URL] {
        try Task.checkCancellation()
        guard !discarded, let manifest, let staging,
              fileBytes == byteCount, entryIndex == manifest.entries.count, handle == nil else {
            throw FileTransferFault.invalidContent
        }
        let urls = try folder.publish(roots, from: staging)
        self.staging = nil
        return urls
    }

    func discard() {
        discarded = true
        try? handle?.close()
        handle = nil
        if let staging {
            folder.discard(staging)
            self.staging = nil
        }
    }

    private func append(_ payload: Data) throws {
        var bytes = payload
        if manifest == nil {
            let prefix = bytes.prefix(manifestByteCount - manifestData.count)
            manifestData.append(prefix)
            bytes = bytes.dropFirst(prefix.count)
            guard manifestData.count == manifestByteCount else { return }
            manifest = try FileManifest(manifestData, byteCount: byteCount)
            manifestData = Data()
            staging = try folder.makeStagingDirectory()
            try prepareNextFile()
        }
        while !bytes.isEmpty {
            try Task.checkCancellation()
            guard let handle, remainingInFile > 0 else { throw FileTransferFault.invalidContent }
            let part = bytes.prefix(remainingInFile)
            try handle.write(contentsOf: part)
            remainingInFile -= part.count
            fileBytes += part.count
            bytes = bytes.dropFirst(part.count)
            if remainingInFile == 0 {
                try handle.close()
                self.handle = nil
                try prepareNextFile()
            }
        }
    }

    private func prepareNextFile() throws {
        guard let manifest, let staging else { throw FileTransferFault.invalidContent }
        while entryIndex < manifest.entries.count {
            try Task.checkCancellation()
            let entry = manifest.entries[entryIndex]
            entryIndex += 1
            let path = entry.pathKey
            let parent: URL
            if path.count == 1 {
                directories.removeAll(keepingCapacity: true)
                parent = staging.appendingPathComponent(String(entry.root), isDirectory: true)
                guard mkdir(parent.path, 0o700) == 0 else { throw fileSystemError() }
            } else {
                guard let directory = directories[Array(path.dropLast())] else {
                    throw FileTransferFault.invalidContent
                }
                parent = directory
            }

            let isDirectory = entry.byteCount == nil
            let (url, file) = try makeEntry(entry, in: parent)
            if path.count == 1 {
                roots.append(StagedFile(url: url, name: entry.name, isDirectory: isDirectory))
            }
            if let file, let size = entry.byteCount {
                fileName = entry.name
                if size > 0 {
                    handle = file
                    remainingInFile = size
                    return
                }
                try file.close()
            } else {
                directories[path] = url
                if fileName == nil { fileName = entry.name }
            }
        }
    }

    private func makeEntry(_ entry: FileManifest.Entry, in parent: URL) throws -> (URL, FileHandle?) {
        let isDirectory = entry.byteCount == nil
        return try placeWithoutReplacing(entry.name, isDirectory: isDirectory, in: parent) { url in
            if isDirectory {
                guard mkdir(url.path, 0o755) == 0 else { throw fileSystemError() }
                return (url, nil)
            }
            let mode: mode_t = 0o644 | (entry.executable == true ? S_IXUSR : 0)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
            guard fd >= 0 else { throw fileSystemError() }
            return (url, FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        }
    }
}
