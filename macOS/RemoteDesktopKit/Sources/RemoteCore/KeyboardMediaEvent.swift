import AppKit
import IOKit.hidsystem

package struct KeyboardMediaEvent {
    package let key: PhysicalKey
    package let isDown: Bool
    package let isRepeat: Bool

    package static let eventType = UInt32(NSEvent.EventType.systemDefined.rawValue)

    private static let auxiliaryButtons = Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS)
    private static let keyTypes = [
        "AudioVolumeUp": NX_KEYTYPE_SOUND_UP, "AudioVolumeDown": NX_KEYTYPE_SOUND_DOWN,
        "AudioVolumeMute": NX_KEYTYPE_MUTE, "Eject": NX_KEYTYPE_EJECT,
        "MediaPlayPause": NX_KEYTYPE_PLAY, "MediaTrackNext": NX_KEYTYPE_NEXT,
        "MediaTrackPrevious": NX_KEYTYPE_PREVIOUS,
    ]
    // The Apple top row uses the W3C function-key position even in auxiliary mode.
    private static let capturedCodes = [
        NX_KEYTYPE_BRIGHTNESS_DOWN: "F1", NX_KEYTYPE_BRIGHTNESS_UP: "F2",
        NX_KEYTYPE_ILLUMINATION_DOWN: "F5", NX_KEYTYPE_ILLUMINATION_UP: "F6",
        NX_KEYTYPE_PREVIOUS: "F7", NX_KEYTYPE_REWIND: "F7", NX_KEYTYPE_PLAY: "F8",
        NX_KEYTYPE_NEXT: "F9", NX_KEYTYPE_FAST: "F9",
        NX_KEYTYPE_MUTE: "F10", NX_KEYTYPE_SOUND_DOWN: "F11", NX_KEYTYPE_SOUND_UP: "F12",
        NX_KEYTYPE_EJECT: "Eject",
    ]

    package static func keyType(for code: String) -> UInt16? { keyTypes[code].map(UInt16.init) }

    package init?(cgEvent: CGEvent) {
        guard let event = NSEvent(cgEvent: cgEvent), event.type == .systemDefined,
              event.subtype.rawValue == Self.auxiliaryButtons else { return nil }
        let transition = (event.data1 >> 8) & 0xFF
        switch transition {
        case Int(NSEvent.EventType.keyDown.rawValue): isDown = true
        case Int(NSEvent.EventType.keyUp.rawValue): isDown = false
        default: return nil
        }
        let keyType = UInt16((event.data1 >> 16) & 0xFFFF)
        key = Self.capturedCodes[Int32(keyType)].map { PhysicalKey($0) }
            ?? PhysicalKey(macOSKey: .init(.auxiliary, keyType))
        isRepeat = event.data1 & 1 != 0
    }

    package static func makeEvent(keyType: UInt16, isDown: Bool, isRepeat: Bool, flags: CGEventFlags) -> CGEvent? {
        let transition = isDown ? NSEvent.EventType.keyDown.rawValue : NSEvent.EventType.keyUp.rawValue
        let data = (Int(keyType) << 16) | (Int(transition) << 8) | (isRepeat ? 1 : 0)
        return NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                  modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue) | (transition << 8)),
                                  timestamp: 0, windowNumber: 0, context: nil, subtype: auxiliaryButtons,
                                  data1: data, data2: -1)?.cgEvent
    }
}
