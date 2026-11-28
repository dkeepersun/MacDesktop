import Darwin
import Foundation

public protocol FileReceivingFolder: Sendable {
    func makeStagingDirectory() throws -> FileStagingDirectory
    func publish(_ roots: [StagedFile], from staging: FileStagingDirectory) throws -> [URL]
    func discard(_ staging: FileStagingDirectory)
    func discardStaleTransfers()
}

public struct StagedFile: Sendable {
    public let name: String
    public let isDirectory: Bool
    fileprivate let container: DirectoryEntry
    fileprivate let entry: DirectoryEntry

    package func url(in staging: FileStagingDirectory) -> URL {
        staging.url.appendingPathComponent(container.name, isDirectory: true)
            .appendingPathComponent(entry.name, isDirectory: isDirectory)
    }
}

public final class FileStagingDirectory: Sendable {
    public let url: URL
    fileprivate let root: TransferDirectory
    fileprivate let parent: TransferDirectory

    fileprivate init(url: URL, root: TransferDirectory, parent: TransferDirectory) {
        self.url = url
        self.root = root
        self.parent = parent
    }

    fileprivate func remove(recoveryName: String) throws {
        try root.removeContents()
        let identity = try root.identity
        let originalName = url.lastPathComponent
        let currentName: String?
        if parent.contains(originalName, matching: identity) {
            currentName = originalName
        } else {
            currentName = try parent.names(checkCancellation: false).first { parent.contains($0, matching: identity) }
        }
        guard let currentName else { return }

        // Isolate the empty directory before unlinking its name.
        do {
            try parent.move(currentName, to: parent, as: recoveryName)
        } catch let error as POSIXError where error.code == .ENOENT {
            return
        }
        guard parent.contains(recoveryName, matching: identity) else {
            try parent.move(recoveryName, to: parent, as: currentName)
            return
        }
        try parent.remove(recoveryName, directory: true)
    }
}

public final class LocalReceivingFolder: FileReceivingFolder {
    private static let stagingAttribute = "com.dkeepersun.macdesktop.transfer-staging"
    public let directory: URL
    private let owner: Device.Role

    private var ownerMarker: UInt8 { owner == .host ? 1 : 2 }
    private var pendingAttribute: String { Self.stagingAttribute + ".pending." + owner.rawValue }

    public init(directory: URL, owner: Device.Role) {
        self.directory = directory
        self.owner = owner
    }

    public static func standard(for owner: Device.Role) -> LocalReceivingFolder {
        LocalReceivingFolder(directory: URL.downloadsDirectory.appendingPathComponent("远程桌面", isDirectory: true),
                             owner: owner)
    }

    public func makeStagingDirectory() throws -> FileStagingDirectory {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let parent = try TransferDirectory(url: directory)
        return try withInitializationLock(on: parent) {
            try recoverInterruptedInitialization(in: parent)
            let name = newStagingName()
            // Record the reservation before mkdir so recovery can identify an unmarked directory.
            let bytes = Data(name.utf8)
            guard bytes.withUnsafeBytes({
                fsetxattr(parent.descriptor, pendingAttribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }) == 0 else { throw fileSystemError() }
            do {
                let root = try parent.makeDirectory(name, mode: 0o700)
                try root.lock(LOCK_EX)
                try mark(root)
                try clearReservation(on: parent)
                return stagingDirectory(named: name, root: root, parent: parent)
            } catch let error as POSIXError where error.code == .EEXIST {
                try? clearReservation(on: parent)
                throw error
            } catch {
                try? recoverInterruptedInitialization(in: parent)
                throw error
            }
        }
    }

    public func publish(_ roots: [StagedFile], from staging: FileStagingDirectory) throws -> [URL] {
        guard staging.parent.matches(directory) else { throw POSIXError(.ENOENT) }
        let published = try roots.map { item in
            let container = try staging.root.openDirectory(item.container.name, matching: item.container.identity)
            guard container.contains(item.entry.name, matching: item.entry.identity) else { throw POSIXError(.ENOENT) }
            return try placeWithoutReplacing(item.name, isDirectory: item.isDirectory) { name in
                try container.move(item.entry.name, to: staging.parent, as: name)
                return directory.appendingPathComponent(name, isDirectory: item.isDirectory)
            }
        }
        try Task.checkCancellation()
        try staging.remove(recoveryName: newStagingName())
        guard staging.parent.matches(directory) else { throw POSIXError(.ENOENT) }
        return published
    }

    public func discard(_ staging: FileStagingDirectory) {
        try? staging.remove(recoveryName: newStagingName())
    }

    public func discardStaleTransfers() {
        guard let parent = try? TransferDirectory(url: directory) else { return }
        try? withInitializationLock(on: parent) { try recoverInterruptedInitialization(in: parent) }
        guard let names = try? parent.names(checkCancellation: false) else { return }
        for name in names where isStagingName(name) {
            guard let root = try? parent.openDirectory(name), (try? root.lock(LOCK_EX | LOCK_NB)) != nil,
                  owns(root) else { continue }
            discard(stagingDirectory(named: name, root: root, parent: parent))
        }
    }

    private func withInitializationLock<Result>(on parent: TransferDirectory, _ body: () throws -> Result) throws -> Result {
        try parent.lock(LOCK_EX)
        defer { _ = flock(parent.descriptor, LOCK_UN) }
        return try body()
    }

    private func recoverInterruptedInitialization(in parent: TransferDirectory) throws {
        let capacity = 255
        var bytes = [UInt8](repeating: 0, count: capacity)
        let count = fgetxattr(parent.descriptor, pendingAttribute, &bytes, capacity, 0, 0)
        if count < 0 {
            guard errno == ENOATTR else { throw fileSystemError() }
            return
        }
        if let name = String(bytes: bytes.prefix(count), encoding: .utf8), isStagingName(name),
           let root = try? parent.openDirectory(name) {
            try root.lock(LOCK_EX | LOCK_NB)
            if fgetxattr(root.descriptor, Self.stagingAttribute, nil, 0, 0, 0) < 0, errno == ENOATTR,
               try descriptorMetadata(root.descriptor).st_mode & 0o777 == 0o700,
               try root.names(checkCancellation: false).isEmpty {
                try mark(root)
            }
            if owns(root) {
                try stagingDirectory(named: name, root: root, parent: parent).remove(recoveryName: newStagingName())
            }
        }
        try clearReservation(on: parent)
    }

    private func mark(_ root: TransferDirectory) throws {
        var marker = ownerMarker
        guard fsetxattr(root.descriptor, Self.stagingAttribute, &marker, 1, 0, XATTR_CREATE) == 0
        else { throw fileSystemError() }
    }

    private func owns(_ root: TransferDirectory) -> Bool {
        var marker: UInt8 = 0
        return fgetxattr(root.descriptor, Self.stagingAttribute, &marker, 1, 0, 0) == 1 && marker == ownerMarker
    }

    private func clearReservation(on parent: TransferDirectory) throws {
        guard fremovexattr(parent.descriptor, pendingAttribute, 0) == 0 || errno == ENOATTR
        else { throw fileSystemError() }
    }

    private func stagingDirectory(named name: String, root: TransferDirectory, parent: TransferDirectory) -> FileStagingDirectory {
        FileStagingDirectory(url: directory.appendingPathComponent(name, isDirectory: true), root: root, parent: parent)
    }

    private var stagingPrefix: String { ".transfer-\(owner.rawValue)-" }
    private func newStagingName() -> String { stagingPrefix + UUID().uuidString }

    private func isStagingName(_ name: String) -> Bool {
        name.hasPrefix(stagingPrefix) && UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil
    }
}

fileprivate struct DirectoryEntry: Sendable {
    let name: String
    let identity: FileIdentity
}

private func placeWithoutReplacing<Result>(
    _ name: String, isDirectory: Bool, place: (String) throws -> Result
) throws -> Result {
    var number = 1
    while true {
        try Task.checkCancellation()
        let candidate = numberedName(name, isDirectory: isDirectory, number: number)
        do {
            return try place(candidate)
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
}

public struct FileTransferConfiguration: Sendable {
    public let receivingFolder: any FileReceivingFolder
    let confirm: @MainActor @Sendable (LargeFileConfirmation) async -> Bool

    public init(
        receivingFolder: any FileReceivingFolder,
        confirmLargeFiles: @escaping @MainActor @Sendable (LargeFileConfirmation) async -> Bool = { _ in false }
    ) {
        self.receivingFolder = receivingFolder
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

        var name: String { path.last ?? "" }
        var pathKey: [Data] { path.map { Data($0.utf8) } }
    }

    static let maximumManifestBytes = 16 * 1024 * 1024
    static let maximumWireBytes = (Int(UInt32.max) + 1) * TransferChunk.maximumPayloadSize
    static let confirmationThreshold = 2 * 1024 * 1024 * 1024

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

fileprivate struct FileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let generation: UInt32

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        generation = info.st_gen
    }
}

private func descriptorMetadata(_ descriptor: Int32) throws -> stat {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw fileSystemError() }
    return info
}

fileprivate final class TransferDirectory: Sendable {
    enum AccessError: Error { case symbolicLink }

    let descriptor: Int32

    private init(_ descriptor: Int32) throws {
        guard descriptor >= 0 else { throw fileSystemError() }
        self.descriptor = descriptor
    }

    convenience init(url: URL) throws {
        try self.init(Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    deinit { close(descriptor) }

    var identity: FileIdentity { get throws { try FileIdentity(descriptorMetadata(descriptor)) } }

    // Resolve absolute parents one component at a time. O_NOFOLLOW only protects the last component.
    static func open(components: [String]) throws -> TransferDirectory {
        var directory = try TransferDirectory(Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        for component in components {
            try Task.checkCancellation()
            let info = try directory.metadata(for: component)
            if info.st_mode & S_IFMT == S_IFLNK { throw AccessError.symbolicLink }
            directory = try directory.openDirectory(component, matching: FileIdentity(info))
        }
        return directory
    }

    func metadata(for name: String) throws -> stat {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw fileSystemError() }
        return info
    }

    func openDirectory(_ name: String) throws -> TransferDirectory {
        try TransferDirectory(openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    func openDirectory(_ name: String, matching identity: FileIdentity) throws -> TransferDirectory {
        let directory = try openDirectory(name)
        guard try directory.identity == identity else { throw FileTransferFault.sourceChanged }
        return directory
    }

    func lock(_ flags: Int32) throws {
        guard flock(descriptor, flags) == 0 else { throw fileSystemError() }
    }

    func makeDirectory(_ name: String, mode: mode_t) throws -> TransferDirectory {
        guard mkdirat(descriptor, name, mode) == 0 else { throw fileSystemError() }
        return try openDirectory(name)
    }

    func makeFile(_ name: String) throws -> FileHandle {
        let fd = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw fileSystemError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func contains(_ name: String, matching identity: FileIdentity) -> Bool {
        (try? FileIdentity(metadata(for: name))) == identity
    }

    func matches(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (try? identity) == FileIdentity(info)
    }

    func move(_ name: String, to destination: TransferDirectory, as newName: String) throws {
        guard renameatx_np(descriptor, name, destination.descriptor, newName, UInt32(RENAME_EXCL)) == 0 else {
            throw fileSystemError()
        }
    }

    func remove(_ name: String, directory: Bool = false) throws {
        guard unlinkat(descriptor, name, directory ? AT_REMOVEDIR : 0) == 0 || errno == ENOENT else {
            throw fileSystemError()
        }
    }

    func openPath(_ path: [DirectoryEntry]) throws -> TransferDirectory {
        try path.reduce(self) { directory, entry in
            try directory.openDirectory(entry.name, matching: entry.identity)
        }
    }

    func removeContents() throws {
        let device = try identity.device
        var directory = self
        var remaining = try names(checkCancellation: false)[...]
        var ancestors: [(entry: DirectoryEntry, siblings: ArraySlice<String>)] = []
        while true {
            if let name = remaining.popFirst() {
                let info: stat
                do {
                    info = try directory.metadata(for: name)
                } catch let error as POSIXError where error.code == .ENOENT {
                    continue
                }
                if info.st_mode & S_IFMT == S_IFDIR {
                    guard info.st_dev == device else { continue }
                    let entry = DirectoryEntry(name: name, identity: FileIdentity(info))
                    ancestors.append((entry, remaining))
                    directory = try directory.openDirectory(name, matching: entry.identity)
                    remaining = try directory.names(checkCancellation: false)[...]
                } else {
                    try directory.remove(name)
                }
            } else if let ancestor = ancestors.popLast() {
                // Reopen verified ancestors so depth does not consume one descriptor per directory.
                directory = try openPath(ancestors.map(\.entry))
                if directory.contains(ancestor.entry.name, matching: ancestor.entry.identity) {
                    try directory.remove(ancestor.entry.name, directory: true)
                }
                remaining = ancestor.siblings
            } else {
                return
            }
        }
    }

    func names(checkCancellation: Bool = true) throws -> [String] {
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
            if checkCancellation { try Task.checkCancellation() }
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

    func openFile(_ name: String, matching identity: FileIdentity, size: Int) throws -> FileHandle {
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw fileSystemError() }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        let info = try descriptorMetadata(file)
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size == size, FileIdentity(info) == identity else {
            throw FileTransferFault.sourceChanged
        }
        return handle
    }
}

struct FileSelection: Sendable {
    fileprivate struct Root: Sendable {
        let parentComponents: [String]
        let parentIdentity: FileIdentity
    }

    fileprivate struct SourceEntry: Sendable {
        let manifest: FileManifest.Entry
        let identity: FileIdentity
        let ancestors: [FileIdentity]
    }

    let manifest: Data
    fileprivate let entries: [SourceEntry]
    fileprivate let roots: [Root]
    let byteCount: Int
    let skippedLinks: Int
    let confirmation: LargeFileConfirmation?
    var firstName: String? { entries.first?.manifest.name }

    init(urls: [URL]) throws {
        var entries: [SourceEntry] = []
        var manifest = Data([0x5B])
        let encoder = JSONEncoder()
        var roots: [Root] = []
        var total = 0
        var links = 0
        var largeFileCount = 0
        var largest: FileManifest.Entry?

        func scan(in base: TransferDirectory, root: Int, name: String) throws {
            var parent = base
            var ancestors: [DirectoryEntry] = []
            var remaining = [name][...]
            var siblingGroups: [ArraySlice<String>] = []
            while true {
                try Task.checkCancellation()
                guard let name = remaining.popFirst() else {
                    guard let siblings = siblingGroups.popLast() else { return }
                    ancestors.removeLast()
                    remaining = siblings
                    if !remaining.isEmpty { parent = try base.openPath(ancestors) }
                    continue
                }
                let info = try parent.metadata(for: name)
                let type = info.st_mode & S_IFMT
                if type == S_IFLNK {
                    links += 1
                    continue
                }
                guard type == S_IFREG || type == S_IFDIR else { throw FileTransferFault.sourceChanged }
                let identity = FileIdentity(info)
                let size = type == S_IFREG ? Int(info.st_size) : nil
                let entry = FileManifest.Entry(root: root, path: ancestors.map(\.name) + [name], byteCount: size)
                let encoded = try encoder.encode(entry)
                guard encoded.count <= FileManifest.maximumManifestBytes - manifest.count - 2 else {
                    throw FileTransferFault.sourceChanged
                }
                if !entries.isEmpty { manifest.append(0x2C) }
                manifest.append(encoded)
                entries.append(SourceEntry(manifest: entry, identity: identity, ancestors: ancestors.map(\.identity)))
                if let size {
                    guard (0...(FileManifest.maximumWireBytes - total)).contains(size) else {
                        throw FileTransferFault.sourceChanged
                    }
                    total += size
                    if size > FileManifest.confirmationThreshold {
                        largeFileCount += 1
                        if size > (largest?.byteCount ?? 0) { largest = entry }
                    }
                } else {
                    let directory = try parent.openDirectory(name, matching: identity)
                    let children = try directory.names()
                    if !children.isEmpty {
                        // Keep the identities and sibling names, and release the parent descriptor.
                        siblingGroups.append(remaining)
                        ancestors.append(DirectoryEntry(name: name, identity: identity))
                        remaining = children[...]
                        parent = directory
                    }
                }
            }
        }

        for url in urls {
            let path = url.path
            let components = path.split(separator: "/").map(String.init)
            guard url.isFileURL, path.hasPrefix("/"), let name = components.last,
                  components.allSatisfy(FileManifest.validComponent) else {
                throw FileTransferFault.sourceChanged
            }
            let parentComponents = Array(components.dropLast())
            let parent: TransferDirectory
            do {
                parent = try TransferDirectory.open(components: parentComponents)
            } catch TransferDirectory.AccessError.symbolicLink {
                links += 1
                continue
            }
            let previous = entries.count
            try scan(in: parent, root: roots.count, name: name)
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
            LargeFileConfirmation(fileName: $0.name, byteCount: $0.byteCount ?? 0, fileCount: largeFileCount)
        }
    }
}

actor FileTransferReader {
    struct Batch: Sendable {
        let packets: [Data]
        let fileName: String
        let fileBytes: Int
    }

    private let selection: FileSelection
    private var manifestOffset = 0
    private var entryIndex = 0
    private var file: FileHandle?
    private var remainingInFile = 0
    private var fileBytes = 0
    private var currentName: String

    init(selection: FileSelection) {
        self.selection = selection
        currentName = selection.firstName ?? ""
    }

    func readBatch(id: UUID, startingAt sequence: Int, limit: Int) throws -> Batch {
        let wireBytes = selection.manifest.count + selection.byteCount
        var offset = manifestOffset + fileBytes
        var packets: [Data] = []
        while packets.count < limit, offset < wireBytes {
            try Task.checkCancellation()
            let length = min(TransferChunk.maximumPayloadSize, wireBytes - offset)
            let payload = try read(length)
            let chunk = TransferChunk(kind: .file, id: id, sequence: UInt32(sequence + packets.count), payload: payload)
            packets.append(chunk.encode())
            offset += length
        }
        return Batch(packets: packets, fileName: currentName, fileBytes: fileBytes)
    }

    private func read(_ length: Int) throws -> Data {
        let manifestEnd = min(manifestOffset + length, selection.manifest.count)
        var data = selection.manifest.subdata(in: manifestOffset..<manifestEnd)
        manifestOffset = manifestEnd
        while data.count < length {
            try Task.checkCancellation()
            if remainingInFile == 0 { try openNextFile() }
            let requested = min(remainingInFile, length - data.count)
            guard let bytes = try file?.read(upToCount: requested), !bytes.isEmpty else {
                throw FileTransferFault.sourceChanged
            }
            data.append(bytes)
            fileBytes += bytes.count
            remainingInFile -= bytes.count
            if remainingInFile == 0 {
                try file?.close()
                file = nil
            }
        }
        return data
    }

    private func openNextFile() throws {
        while entryIndex < selection.entries.count {
            let source = selection.entries[entryIndex]
            let entry = source.manifest
            entryIndex += 1
            guard let size = entry.byteCount, size > 0 else { continue }
            let root = selection.roots[entry.root]
            var directory = try TransferDirectory.open(components: root.parentComponents)
            guard try directory.identity == root.parentIdentity else { throw FileTransferFault.sourceChanged }
            for (component, identity) in zip(entry.path.dropLast(), source.ancestors) {
                directory = try directory.openDirectory(component, matching: identity)
            }
            file = try directory.openFile(entry.name, matching: source.identity, size: size)
            remainingInFile = size
            currentName = entry.name
            return
        }
        throw FileTransferFault.sourceChanged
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
    private var staging: FileStagingDirectory?
    private var roots: [StagedFile] = []
    private var directories: [[Data]: [DirectoryEntry]] = [:]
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
            let parent: TransferDirectory
            let parentPath: [DirectoryEntry]
            if path.count == 1 {
                directories.removeAll(keepingCapacity: true)
                let container = String(entry.root)
                parent = try staging.root.makeDirectory(container, mode: 0o700)
                parentPath = [DirectoryEntry(name: container, identity: try parent.identity)]
            } else {
                guard let ancestors = directories[Array(path.dropLast())] else {
                    throw FileTransferFault.invalidContent
                }
                parentPath = ancestors
                parent = try staging.root.openPath(ancestors)
            }

            let isDirectory = entry.byteCount == nil
            let (created, file) = try makeEntry(named: entry.name, isDirectory: isDirectory, in: parent)
            if path.count == 1 {
                roots.append(StagedFile(name: entry.name, isDirectory: isDirectory,
                                        container: parentPath[0], entry: created))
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
                directories[path] = parentPath + [created]
                if fileName == nil { fileName = entry.name }
            }
        }
    }

    private func makeEntry(
        named name: String, isDirectory: Bool, in parent: TransferDirectory
    ) throws -> (DirectoryEntry, FileHandle?) {
        try placeWithoutReplacing(name, isDirectory: isDirectory) { name in
            if isDirectory {
                let directory = try parent.makeDirectory(name, mode: 0o755)
                return (DirectoryEntry(name: name, identity: try directory.identity), nil)
            }
            let file = try parent.makeFile(name)
            let identity = try FileIdentity(descriptorMetadata(file.fileDescriptor))
            return (DirectoryEntry(name: name, identity: identity), file)
        }
    }
}
