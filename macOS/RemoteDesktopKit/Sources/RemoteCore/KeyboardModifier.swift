import Carbon
import CoreGraphics

package struct KeyboardModifier: Sendable {
    package let deviceFlag: CGEventFlags
    package let flags: CGEventFlags

    private init(_ flag: CGEventFlags, _ deviceFlag: UInt64) {
        self.deviceFlag = CGEventFlags(rawValue: deviceFlag)
        flags = flag.union(self.deviceFlag)
    }

    package static func matching(_ key: CGKeyCode) -> Self? {
        modifiers[Int(key)]
    }

    package static func matching(_ key: PhysicalKey) -> Self? {
        key.virtualKey.flatMap { matching($0) }
    }

    package static let allFlags = modifiers.values.reduce(into: CGEventFlags()) { $0.formUnion($1.flags) }

    // NX_DEVICE*KEYMASK in IOLLEvent.h distinguishes the two sides of each modifier.
    private static let modifiers: [Int: Self] = [
        kVK_Control: .init(.maskControl, 0x0001),
        kVK_RightControl: .init(.maskControl, 0x2000),
        kVK_Shift: .init(.maskShift, 0x0002),
        kVK_RightShift: .init(.maskShift, 0x0004),
        kVK_Command: .init(.maskCommand, 0x0008),
        kVK_RightCommand: .init(.maskCommand, 0x0010),
        kVK_Option: .init(.maskAlternate, 0x0020),
        kVK_RightOption: .init(.maskAlternate, 0x0040),
        kVK_Function: .init(.maskSecondaryFn, CGEventFlags.maskSecondaryFn.rawValue),
    ]
}
