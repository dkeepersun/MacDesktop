import Foundation

package struct TransferControl: Codable {
    package enum Kind: String, Codable {
        case start, end, cancel, ack, error, clipboardSync, fileStart, fileProgress
    }

    package enum Failure: String, Codable {
        case invalidContent, clipboardWriteFailed, clipboardTooLarge, clipboardTooManyItems, fileTransferFailed
    }

    package var type: Kind
    package var transferID: UUID
    package var contentType: String?
    package var manifestByteCount: Int?
    package var byteCount: Int?
    package var revision: UInt64?
    package var enabled: Bool?
    package var reason: Failure?
    package var nextSequence: Int?

    package init(
        _ type: Kind, id: UUID, contentType: String? = nil, byteCount: Int? = nil, manifestByteCount: Int? = nil,
        revision: UInt64? = nil, enabled: Bool? = nil, reason: Failure? = nil, nextSequence: Int? = nil
    ) {
        self.type = type
        transferID = id
        self.contentType = contentType
        self.byteCount = byteCount
        self.manifestByteCount = manifestByteCount
        self.revision = revision
        self.enabled = enabled
        self.reason = reason
        self.nextSequence = nextSequence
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
        guard packet.count > Self.headerSize, packet.count <= Self.maximumPacketSize,
              let id = Self.transferID(in: packet) else { return nil }
        let sequence = packet.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
        }
        self.init(id: id, sequence: UInt32(bigEndian: sequence),
                  payload: packet.dropFirst(Self.headerSize))
    }

    static func transferID(in packet: Data) -> UUID? {
        guard packet.count >= MemoryLayout<uuid_t>.size else { return nil }
        return packet.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    package func encode() -> Data {
        var packet = withUnsafeBytes(of: id.uuid) { Data($0) }
        withUnsafeBytes(of: sequence.bigEndian) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }
}
