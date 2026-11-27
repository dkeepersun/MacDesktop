import AppKit
import ControllerCore
import RemoteCore
import Testing

enum AuxiliaryKeyState: Int, CaseIterable {
    case down = 0x0A00
    case repeated = 0x0A01
    case up = 0x0B00
}

func auxiliaryKeyEvent(action: Int, state: AuxiliaryKeyState, sender: UInt64 = 0) throws -> CGEvent {
    let event = try #require(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                               data1: (action << 16) | state.rawValue, data2: -1)?.cgEvent)
    try setNativeKeySender(sender, on: event)
    return event
}

func virtualKeyEvent(code: CGKeyCode, isDown: Bool, isRepeat: Bool = false, sender: UInt64) throws -> CGEvent {
    let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown))
    event.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
    try setNativeKeySender(sender, on: event)
    return event
}

private func setNativeKeySender(_ sender: UInt64, on event: CGEvent) throws {
    if sender != 0 {
        let senderField = try #require(CGEventField(rawValue: 87))
        event.setIntegerValueField(senderField, value: Int64(bitPattern: sender))
        try #require(event.getIntegerValueField(senderField) == Int64(bitPattern: sender))
    }
}

@MainActor private func decodedKeyEvent(
    _ event: CGEvent, through tap: QuartzKeyboardEventTap = QuartzKeyboardEventTap()
) throws -> ControllerKeyEvent {
    var inputs: [ControllerKeyEvent] = []
    #expect(tap.handleKeyEvent(event) {
        inputs.append($0)
        return true
    })
    try #require(inputs.count == 1)
    return try #require(inputs.first)
}

@Test(arguments: [
    (0x10, "MediaPlayPause"), (0x11, "MediaTrackNext"), (0x12, "MediaTrackPrevious"),
    (0x13, "MediaTrackNext"), (0x14, "MediaTrackPrevious"),
    (0x00, "AudioVolumeUp"), (0x01, "AudioVolumeDown"), (0x07, "AudioVolumeMute"),
])
@MainActor func dedicatedMediaKeysUseMediaCodesForBothTransitions(action: Int, code: String) throws {
    let sender: UInt64 = 0x1_0000_0100
    let tap = QuartzKeyboardEventTap { $0 == sender ? (0x046D, false) : (nil, false) }
    for state in [AuxiliaryKeyState.down, .up] {
        let event = try auxiliaryKeyEvent(action: action, state: state, sender: sender)
        let input = try decodedKeyEvent(event, through: tap)
        #expect(input.key == PhysicalKey(code))
        #expect(input.isDown == (state == .down))
        #expect(!input.isRepeat)
    }
}

@Test @MainActor func externalVolumeGestureRemainsIndependentOfItsStandardFunctionKey() throws {
    let sender: UInt64 = 0x1_0000_0100
    let tap = QuartzKeyboardEventTap { _ in (0x046D, false) }
    let events: [(CGEvent, PhysicalKey, Bool)] = [
        (try virtualKeyEvent(code: 0x6F, isDown: true, sender: sender), "F12", true),
        (try auxiliaryKeyEvent(action: 0x00, state: .down, sender: sender), "AudioVolumeUp", true),
        (try virtualKeyEvent(code: 0x48, isDown: false, sender: 0), "AudioVolumeUp", false),
        (try virtualKeyEvent(code: 0x6F, isDown: false, sender: sender), "F12", false),
    ]
    for (event, code, isDown) in events {
        let input = try decodedKeyEvent(event, through: tap)
        #expect(input.key == code)
        #expect(input.isDown == isDown)
    }
}

// The auxiliary types are from Apple's ev_keymap.h. The virtual key codes are
// from HIToolbox's Events.h and the physical positions from Apple's keyboard guide.
@Test(arguments: [
    (3, 0x7A, "F1"), (2, 0x78, "F2"), (22, 0x60, "F5"), (21, 0x61, "F6"),
    (18, 0x62, "F7"), (20, 0x62, "F7"), (16, 0x64, "F8"), (17, 0x65, "F9"), (19, 0x65, "F9"),
    (7, 0x6D, "F10"), (1, 0x67, "F11"), (0, 0x6F, "F12"),
] as [(Int, CGKeyCode, String)])
@MainActor func appleTopRowUsesTheSamePhysicalCodeInBothModes(
    key: (auxiliaryType: Int, virtualKey: CGKeyCode, code: String)
) throws {
    let sender: UInt64 = 0x1_0000_0110
    let auxiliaryTap = QuartzKeyboardEventTap { $0 == sender ? (0x05AC, false) : (nil, false) }
    let standardTap = QuartzKeyboardEventTap { $0 == sender ? (0x05AC, false) : (nil, false) }
    for state in AuxiliaryKeyState.allCases {
        let isDown = state != .up
        let repeats = state == .repeated
        let auxiliary = try auxiliaryKeyEvent(action: key.auxiliaryType, state: state, sender: sender)
        let standard = try virtualKeyEvent(code: key.virtualKey, isDown: isDown, isRepeat: repeats, sender: sender)

        for (event, tap) in [(auxiliary, auxiliaryTap), (standard, standardTap)] {
            let input = try decodedKeyEvent(event, through: tap)
            #expect(input.key == PhysicalKey(key.code))
            #expect(input.isDown == isDown)
            #expect(input.isRepeat == repeats)
        }
    }
}

@Test(arguments: [false, true], [(true, true), (true, false), (false, true), (false, false)])
@MainActor func anApplePressCanReleaseThroughEitherNativeFormat(
    auxiliaryDown: Bool, knownSender: (down: Bool, up: Bool)
) throws {
    let sender: UInt64 = 0x1_0000_0110
    let downSender: UInt64 = knownSender.down ? sender : 0
    let upSender: UInt64 = knownSender.up ? sender : 0
    let tap = QuartzKeyboardEventTap { $0 == sender ? (0x05AC, false) : (nil, false) }
    let down = try auxiliaryDown ? auxiliaryKeyEvent(action: 0x10, state: .down, sender: downSender)
        : virtualKeyEvent(code: 0x64, isDown: true, sender: downSender)
    let up = try auxiliaryDown ? virtualKeyEvent(code: 0x64, isDown: false, sender: upSender)
        : auxiliaryKeyEvent(action: 0x10, state: .up, sender: upSender)
    for _ in 0..<2 {
        #expect(try decodedKeyEvent(down, through: tap).key == "F8")
        let released = try decodedKeyEvent(up, through: tap)
        #expect(released.key == "F8")
        #expect(!released.isDown)
    }
}

@Test(arguments: [
    (0, 0x1_0000_0100), (0x1_0000_0120, 0x1_0000_0120),
    (0x1_0000_0120, 0),
] as [(UInt64, UInt64)])
@MainActor func anUnidentifiedMediaPressKeepsItsFunctionCodeThroughRelease(senders: (down: UInt64, up: UInt64)) throws {
    let external: UInt64 = 0x1_0000_0100
    let tap = QuartzKeyboardEventTap { $0 == external ? (0x046D, false) : (nil, false) }
    let down = try auxiliaryKeyEvent(action: 0x10, state: .down, sender: senders.down)
    let up = try auxiliaryKeyEvent(action: 0x10, state: .up, sender: senders.up)
    #expect(try decodedKeyEvent(down, through: tap).key == "F8")
    #expect(try decodedKeyEvent(up, through: tap).key == "F8")
}

@Test(arguments: [
    (0x11, 0x13, "F9", "MediaTrackNext"), (0x12, 0x14, "F7", "MediaTrackPrevious"),
], [true, false])
@MainActor func trackKeyTransitionsCanUseEitherNativeAction(
    actions: (track: Int, seek: Int, functionCode: String, mediaCode: String), fromApple: Bool
) throws {
    let sender: UInt64 = 0x1_0000_0110
    let tap = QuartzKeyboardEventTap { _ in (fromApple ? 0x05AC : 0x046D, false) }
    let pressAction = fromApple ? actions.seek : actions.track
    let releaseAction = fromApple ? actions.track : actions.seek
    let expected = PhysicalKey(fromApple ? actions.functionCode : actions.mediaCode)
    let down = try auxiliaryKeyEvent(action: pressAction, state: .down, sender: sender)
    let repeatKey = try auxiliaryKeyEvent(action: releaseAction, state: .repeated, sender: sender)
    let up = try auxiliaryKeyEvent(action: releaseAction, state: .up, sender: sender)
    #expect(try decodedKeyEvent(down, through: tap).key == expected)
    #expect(try decodedKeyEvent(repeatKey, through: tap).key == expected)
    #expect(try decodedKeyEvent(up, through: tap).key == expected)
}

@Test(arguments: [
    (0xA0, 0x63, "F3"), (0x81, 0x76, "F4"), (0x83, 0x76, "F4"),
    (0xB0, 0x60, "F5"), (0xB2, 0x61, "F6"),
] as [(CGKeyCode, CGKeyCode, String)], [true, false])
@MainActor func appleTopRowVirtualKeysUseTheSamePhysicalCodeInBothModes(
    key: (systemKey: CGKeyCode, functionKey: CGKeyCode, code: String), isDown: Bool
) throws {
    for virtualKey in [key.systemKey, key.functionKey] {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: virtualKey, keyDown: isDown))
        let input = try decodedKeyEvent(event)
        #expect(input.key == PhysicalKey(key.code))
        #expect(input.isDown == isDown)
    }
}

@Test(arguments: [
    ([.maskControl, .maskAlternate, .maskCommand], true),
    ([.maskControl, .maskCommand], false),
    ([.maskControl, .maskAlternate, .maskCommand, .maskShift], false),
    ([.maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn], false),
] as [(CGEventFlags, Bool)])
@MainActor func quartzReportsTheCaptureShortcutModifiers(flags: CGEventFlags, matches: Bool) throws {
    let escape = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0x35, keyDown: true))
    escape.flags = flags
    let input = try decodedKeyEvent(escape)
    #expect(input.key?.code == "Escape")
    #expect(input.hasCaptureShortcutModifiers == matches)
}

@Test(arguments: [true, false])
@MainActor func quartzPreservesUnidentifiedAuxiliaryAndVirtualKeys(isDown: Bool) throws {
    let illuminationToggle = try auxiliaryKeyEvent(action: 23, state: isDown ? .down : .up)
    let vendorKey = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 200, keyDown: isDown))
    let events: [(CGEvent, PhysicalKey.MacOSKey)] = [
        (illuminationToggle, .init(.auxiliary, 23)), (vendorKey, .init(.virtual, 200)),
    ]
    for (event, nativeKey) in events {
        let input = try decodedKeyEvent(event)
        #expect(input.key?.code == "Unidentified")
        #expect(input.key?.macOSKey == nativeKey)
        #expect(input.isDown == isDown)
    }
}
