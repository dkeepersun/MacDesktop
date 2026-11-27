import Darwin
import Foundation

public protocol FileReceivingFolder: Sendable {
    func makeStagingDirectory() throws -> URL
    func publish(_ roots: [StagedFile], from staging: URL) throws -> [URL]
    func discard(_ staging: URL)
}

public struct StagedFile: Sendable {
    public let url: URL
    public let name: String
    public let isDirectory: Bool
}

public struct LocalReceivingFolder: FileReceivingFolder {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static var downloads: Self {
        Self(directory: URL.downloadsDirectory.appendingPathComponent("远程桌面", isDirectory: true))
    }

    public func makeStagingDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".transfer-\(UUID())", isDirectory: true)
        guard mkdir(staging.path, 0o700) == 0 else { throw fileSystemError() }
        return staging
    }

    public func publish(_ roots: [StagedFile], from staging: URL) throws -> [URL] {
        var published: [URL] = []
        do {
            for item in roots {
                try Task.checkCancellation()
                published.append(try moveWithoutReplacing(item))
            }
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: staging)
            return published
        } catch {
            for url in published.reversed() { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    public func discard(_ staging: URL) {
        try? FileManager.default.removeItem(at: staging)
    }

    private func moveWithoutReplacing(_ item: StagedFile) throws -> URL {
        var number = 1
        while true {
            try Task.checkCancellation()
            let candidate = numberedName(item.name, isDirectory: item.isDirectory, number: number)
            let url = directory.appendingPathComponent(candidate, isDirectory: item.isDirectory)
            if renamex_np(item.url.path, url.path, UInt32(RENAME_EXCL)) == 0 { return url }
            guard errno == EEXIST else { throw fileSystemError() }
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

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0) && !name.utf8.contains(47)
    }
}

struct FileSelection: Sendable {
    let manifest: Data
    let entries: [FileManifest.Entry]
    let selectedRoots: [URL]
    let byteCount: Int
    let skippedLinks: Int
    let confirmation: LargeFileConfirmation?

    init(urls: [URL]) throws {
        var entries: [FileManifest.Entry] = []
        var manifest = Data([0x5B])
        let encoder = JSONEncoder()
        var roots: [URL] = []
        var total = 0
        var links = 0
        var largeFileCount = 0
        var largest: FileManifest.Entry?

        func scan(_ url: URL, root: Int, path: [String]) throws {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw fileSystemError() }
            let type = info.st_mode & S_IFMT
            if type == S_IFLNK {
                links += 1
                return
            }
            guard type == S_IFREG || type == S_IFDIR else { throw FileTransferFault.sourceChanged }
            let size = type == S_IFREG ? Int(info.st_size) : nil
            let entry = FileManifest.Entry(root: root, path: path, byteCount: size)
            let encoded = try encoder.encode(entry)
            guard encoded.count <= FileManifest.maximumManifestBytes - manifest.count - 2 else {
                throw FileTransferFault.sourceChanged
            }
            if !entries.isEmpty { manifest.append(0x2C) }
            manifest.append(encoded)
            entries.append(entry)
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
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    try scan(url.appendingPathComponent(name), root: root, path: path + [name])
                }
            }
        }

        for url in urls {
            let previous = entries.count
            try scan(url, root: roots.count, path: [url.lastPathComponent])
            if entries.count > previous { roots.append(url) }
        }
        manifest.append(0x5D)
        guard manifest.count <= FileManifest.maximumWireBytes - total else {
            throw FileTransferFault.sourceChanged
        }
        self.manifest = manifest
        self.entries = entries
        selectedRoots = roots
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
        currentName = selection.entries.first?.name ?? ""
    }

    func readBatch(id: UUID, startingAt sequence: Int, limit: Int) throws -> Batch {
        let wireBytes = selection.manifest.count + selection.byteCount
        var offset = manifestOffset + fileBytes
        var packets: [Data] = []
        while packets.count < limit, offset < wireBytes {
            try Task.checkCancellation()
            let length = min(TransferChunk.maximumPayloadSize, wireBytes - offset)
            let payload = try read(length)
            let chunk = TransferChunk(id: id, sequence: UInt32(sequence + packets.count), payload: payload)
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
            let entry = selection.entries[entryIndex]
            entryIndex += 1
            guard let size = entry.byteCount, size > 0 else { continue }
            let parent = selection.selectedRoots[entry.root].deletingLastPathComponent()
            var descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { throw fileSystemError() }
            defer { if descriptor >= 0 { close(descriptor) } }
            for (index, component) in entry.path.enumerated() {
                let mode = index == entry.path.count - 1 ? O_NONBLOCK : O_DIRECTORY
                let next = openat(descriptor, component, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | mode)
                guard next >= 0 else { throw fileSystemError() }
                close(descriptor)
                descriptor = next
            }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
                throw FileTransferFault.sourceChanged
            }
            file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            descriptor = -1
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
            let (url, file) = try makeEntry(named: entry.name, isDirectory: isDirectory, in: parent)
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

    private func makeEntry(named name: String, isDirectory: Bool, in parent: URL) throws -> (URL, FileHandle?) {
        var number = 1
        while true {
            try Task.checkCancellation()
            let candidate = numberedName(name, isDirectory: isDirectory, number: number)
            let url = parent.appendingPathComponent(candidate, isDirectory: isDirectory)
            if isDirectory {
                if mkdir(url.path, 0o755) == 0 { return (url, nil) }
            } else {
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
                if fd >= 0 { return (url, FileHandle(fileDescriptor: fd, closeOnDealloc: true)) }
            }
            guard errno == EEXIST else { throw fileSystemError() }
            number += 1
        }
    }
}
