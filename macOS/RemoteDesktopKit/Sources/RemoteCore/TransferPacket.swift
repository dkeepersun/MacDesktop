import Foundation

package struct TransferControl: Codable {
    package enum Kind: String, Codable {
        case start, end, cancel, ack, error, clipboardSync
        case fileStart, fileProgress, fileEnd, fileCancel, fileAck, fileError

        var isFileControl: Bool {
            switch self {
            case .fileStart, .fileProgress, .fileEnd, .fileCancel, .fileAck, .fileError: true
            default: false
            }
        }
    }

    package enum Failure: String, Codable {
        case invalidContent, clipboardWriteFailed, clipboardTooLarge, clipboardTooManyItems, fileTransferFailed
        case sourceChanged
        case receivingDiskFull, receivingFolderUnavailable

        var isReceivingFailure: Bool { self == .receivingDiskFull || self == .receivingFolderUnavailable }
    }

    package enum FileDestination: String, Codable {
        case finder
    }

    package var type: Kind
    package var transferID: UUID
    package var contentType: String?
    package var manifestByteCount: Int?
    package var byteCount: Int?
    package var revision: UInt64?
    package var destination: FileDestination?
    package var enabled: Bool?
    package var reason: Failure?
    private var receivingFailure: String?
    package var nextSequence: Int?

    package var fileFailure: Failure {
        if reason == .fileTransferFailed,
           let detail = receivingFailure.flatMap(Failure.init(rawValue:)), detail.isReceivingFailure {
            return detail
        }
        return reason ?? .fileTransferFailed
    }

    package init(
        _ type: Kind, id: UUID, contentType: String? = nil, byteCount: Int? = nil, manifestByteCount: Int? = nil,
        revision: UInt64? = nil, destination: FileDestination? = nil,
        enabled: Bool? = nil, reason: Failure? = nil, nextSequence: Int? = nil
    ) {
        self.type = type
        transferID = id
        self.contentType = contentType
        self.byteCount = byteCount
        self.manifestByteCount = manifestByteCount
        self.revision = revision
        self.destination = destination
        self.enabled = enabled
        if type == .fileError, let reason, reason.isReceivingFailure {
            // Older senders still recognize the terminal error.
            self.reason = .fileTransferFailed
            receivingFailure = reason.rawValue
        } else {
            self.reason = reason
        }
        self.nextSequence = nextSequence
    }
}

package struct TransferChunk {
    package enum Kind: UInt8 {
        case clipboard = 1
        case file = 2
    }

    private static let sequenceOffset = 17
    private static let headerSize = sequenceOffset + MemoryLayout<UInt32>.size
    package static let maximumPacketSize = 64 * 1024
    package static let maximumPayloadSize = maximumPacketSize - headerSize

    package let kind: Kind
    package let id: UUID
    package let sequence: UInt32
    package let payload: Data

    package init(kind: Kind = .clipboard, id: UUID, sequence: UInt32, payload: Data) {
        self.kind = kind
        self.id = id
        self.sequence = sequence
        self.payload = payload
    }

    package init?(packet: Data) {
        guard packet.count > Self.headerSize, packet.count <= Self.maximumPacketSize,
              let (kind, id) = Self.identity(in: packet) else { return nil }
        let sequence = packet.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: Self.sequenceOffset, as: UInt32.self)
        }
        self.init(kind: kind, id: id, sequence: UInt32(bigEndian: sequence),
                  payload: packet.dropFirst(Self.headerSize))
    }

    static func identity(in packet: Data) -> (kind: Kind, id: UUID)? {
        guard packet.count >= sequenceOffset, let tag = packet.first, let kind = Kind(rawValue: tag) else { return nil }
        let id = packet.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 1, as: uuid_t.self)) }
        return (kind, id)
    }

    package func encode() -> Data {
        var packet = Data([kind.rawValue])
        withUnsafeBytes(of: id.uuid) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: sequence.bigEndian) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }
}
