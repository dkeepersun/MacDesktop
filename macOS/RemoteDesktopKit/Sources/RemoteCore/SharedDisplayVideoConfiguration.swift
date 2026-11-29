import CoreGraphics

public struct SharedDisplayVideoConfiguration: Sendable {
    public enum DegradationPreference: Sendable {
        case maintainResolution
        case maintainFramerate

        public init(_ priority: SessionVideoPriority) {
            self = switch priority {
            case .quality: .maintainResolution
            case .smoothness: .maintainFramerate
            }
        }
    }

    // The 15 Mbps ceiling leaves headroom for scrolling and window dragging on LAN.
    public static let lan = Self(
        maximumWidth: 1920, maximumHeight: 1080, framesPerSecond: 60,
        maximumBitrateBitsPerSecond: 15_000_000, codec: .h264, degradationPreference: .maintainResolution
    )

    public let maximumWidth: Int
    public let maximumHeight: Int
    public let framesPerSecond: Int32
    public let maximumBitrateBitsPerSecond: Int
    public let codec: VideoCodec
    public let degradationPreference: DegradationPreference

    public func captureSize(for displayPixels: CGSize) -> CGSize? {
        let width = displayPixels.width
        let height = displayPixels.height
        guard width.isFinite, height.isFinite, width >= 2, height >= 2 else { return nil }

        let scale = min(1, CGFloat(maximumWidth) / width, CGFloat(maximumHeight) / height)
        // NV12 uses 2×2 chroma blocks. Round each dimension down to an even pixel count.
        return CGSize(width: max(2, Int(width * scale / 2) * 2), height: max(2, Int(height * scale / 2) * 2))
    }
}
