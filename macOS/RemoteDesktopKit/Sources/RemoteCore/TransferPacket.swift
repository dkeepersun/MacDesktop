import Foundation

package struct TransferControl: Codable {
    package enum Kind: String, Codable {
        case start, end, cancel, ack, error, clipboardSync
    }

    package enum Failure: String, Codable {
        case invalidContent, clipboardWriteFailed, clipboardTooLarge
    }

    package struct Representation: Codable {
        package let format: ClipboardFormat
        package let byteCount: Int

        package init(format: ClipboardFormat, byteCount: Int) {
            self.format = format
            self.byteCount = byteCount
        }
    }

    package var type: Kind
    package var transferID: UUID
    package var contentType: String?
    package var representations: [Representation]?
    package var byteCount: Int?
    package var revision: UInt64?
    package var enabled: Bool?
    package var reason: Failure?

    package init(
        _ type: Kind, id: UUID, contentType: String? = nil, representations: [Representation]? = nil, byteCount: Int? = nil,
        revision: UInt64? = nil, enabled: Bool? = nil, reason: Failure? = nil
    ) {
        self.type = type
        transferID = id
        self.contentType = contentType
        self.representations = representations
        self.byteCount = byteCount
        self.revision = revision
        self.enabled = enabled
        self.reason = reason
    }
}

package struct TransferChunk {
    private static let headerSize = 20
    package static let maximumPacketSize = 64 * 1024
    package static let maximumPayloadSize = maximumPacketSize - headerSize

    package let id: UUID
    package let sequence: UInt32
    package let payload: Data

    package init(id: UUID, sequence: UInt32, payload: Data) {
        self.id = id
        self.sequence = sequence
        self.payload = payload
    }

    package init?(packet: Data) {
        guard packet.count > Self.headerSize, packet.count <= Self.maximumPacketSize else { return nil }
        let (bytes, sequence) = packet.withUnsafeBytes {
            ($0.loadUnaligned(as: uuid_t.self), $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
        }
        self.init(id: UUID(uuid: bytes), sequence: UInt32(bigEndian: sequence),
                  payload: packet.dropFirst(Self.headerSize))
    }

    package func encode() -> Data {
        var packet = withUnsafeBytes(of: id.uuid) { Data($0) }
        withUnsafeBytes(of: sequence.bigEndian) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }
}
