import AppKit
import CoreGraphics
import RemoteCore

extension ControllerMouseEvent {
    public init?(scrollWheel event: NSEvent) {
        guard event.type == .scrollWheel, let quartz = event.cgEvent else { return nil }

        func phase(_ field: CGEventField) -> UInt32? {
            let value = quartz.getIntegerValueField(field)
            return value == 0 ? nil : UInt32(exactly: value)
        }

        // AppKit has already applied the local direction preference. Quartz
        // provides the OS's conversion to pixels for a traditional wheel.
        let deltaX = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaX)
            : quartz.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        let deltaY = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY)
            : quartz.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        self = .scroll(ScrollInput(deltaX: deltaX, deltaY: deltaY,
                                   scrollPhase: phase(.scrollWheelEventScrollPhase),
                                   momentumPhase: phase(.scrollWheelEventMomentumPhase)))
    }
}
