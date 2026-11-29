import CoreGraphics

/// Where an original-size picture larger than the window scrolls as the pointer moves.
public enum SessionPan {
    public static let edgeWidth: CGFloat = 24

    /// Returns the picture's visible origin. All values use a top-left origin.
    /// - Parameters:
    ///   - pointer: The pointer location inside the viewport.
    ///   - movement: How far the pointer moved since the previous event.
    ///   - origin: The visible origin before this movement.
    public static func origin(
        for mode: SessionPanMode, pointer: CGPoint, movement: CGVector,
        current origin: CGPoint, viewport: CGSize, content: CGSize
    ) -> CGPoint {
        let x = axis(mode, pointer.x, movement.dx, origin.x, viewport.width, content.width)
        let y = axis(mode, pointer.y, movement.dy, origin.y, viewport.height, content.height)
        return CGPoint(x: x, y: y)
    }

    private static func axis(
        _ mode: SessionPanMode, _ pointer: CGFloat, _ movement: CGFloat, _ origin: CGFloat,
        _ viewport: CGFloat, _ content: CGFloat
    ) -> CGFloat {
        let values = [pointer, movement, origin, viewport, content]
        guard values.allSatisfy(\.isFinite), viewport > 0 else { return origin }
        let range = max(0, content - viewport)
        let next: CGFloat
        switch mode {
        case .followsPointer:
            next = min(1, max(0, pointer / viewport)) * range
        case .atEdges:
            let edge = min(edgeWidth, viewport / 4)
            if pointer <= edge, movement < 0 {
                next = origin + movement
            } else if pointer >= viewport - edge, movement > 0 {
                next = origin + movement
            } else {
                next = origin
            }
        }
        return min(range, max(0, next))
    }
}
