import AppKit

package struct KeyboardMediaEvent {
    package let code: String
    package let isDown: Bool
    package let isRepeat: Bool

    package static let eventType = UInt32(NSEvent.EventType.systemDefined.rawValue)

    // NX_SUBTYPE_AUX_CONTROL_BUTTONS and NX_KEYTYPE_* in the IOKit event headers.
    private static let auxiliaryButtons: Int16 = 8
    private static let codes: [Int: String] = [
        0: "AudioVolumeUp", 1: "AudioVolumeDown", 7: "AudioVolumeMute", 14: "Eject",
        16: "MediaPlayPause", 17: "MediaTrackNext", 18: "MediaTrackPrevious",
    ]
    private static let keyTypes = Dictionary(uniqueKeysWithValues: codes.map { ($0.value, $0.key) })
    // Apple's brightness buttons are dual-purpose F1/F2 keys.
    private static let capturedCodes = codes.merging([2: "F2", 3: "F1"]) { standard, _ in standard }

    package static func supports(_ code: String) -> Bool { keyTypes[code] != nil }

    package init?(cgEvent: CGEvent) {
        guard let event = NSEvent(cgEvent: cgEvent), event.type == .systemDefined,
              event.subtype.rawValue == Self.auxiliaryButtons,
              let code = Self.capturedCodes[(event.data1 >> 16) & 0xFFFF] else { return nil }
        let transition = (event.data1 >> 8) & 0xFF
        switch transition {
        case Int(NSEvent.EventType.keyDown.rawValue): isDown = true
        case Int(NSEvent.EventType.keyUp.rawValue): isDown = false
        default: return nil
        }
        self.code = code
        isRepeat = event.data1 & 1 != 0
    }

    package static func makeEvent(code: String, isDown: Bool, isRepeat: Bool, flags: CGEventFlags) -> CGEvent? {
        guard let keyType = keyTypes[code] else { return nil }
        let transition = isDown ? NSEvent.EventType.keyDown.rawValue : NSEvent.EventType.keyUp.rawValue
        let data = (keyType << 16) | (Int(transition) << 8) | (isRepeat ? 1 : 0)
        return NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                  modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue) | (transition << 8)),
                                  timestamp: 0, windowNumber: 0, context: nil, subtype: auxiliaryButtons,
                                  data1: data, data2: -1)?.cgEvent
    }
}
