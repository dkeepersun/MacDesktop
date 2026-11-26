import CoreGraphics

public struct SharedDisplayConfiguration: Equatable, Sendable {
    public let id: CGDirectDisplayID
    public let logicalSize: CGSize
    public let pixelSize: CGSize

    public init(id: CGDirectDisplayID, logicalSize: CGSize, pixelSize: CGSize) {
        self.id = id
        self.logicalSize = logicalSize
        self.pixelSize = pixelSize
    }
}
