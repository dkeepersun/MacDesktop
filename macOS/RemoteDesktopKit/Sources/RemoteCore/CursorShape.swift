import CryptoKit
import Foundation

public struct CursorShape: Codable, Equatable, Sendable {
    private enum Kind: String, Codable { case cursorShape }
    private var type = Kind.cursorShape
    public let hash: String
    public let hotSpotX: Double
    public let hotSpotY: Double
    public private(set) var image: Data?

    public init(image: Data, hotSpotX: Double, hotSpotY: Double) {
        self.image = image
        self.hash = Self.imageHash(image)
        self.hotSpotX = hotSpotX
        self.hotSpotY = hotSpotY
    }

    public static func imageHash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public var reference: Self {
        var shape = self
        shape.image = nil
        return shape
    }
}
