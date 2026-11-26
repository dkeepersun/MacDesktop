import AppKit
import ControllerCore
import RemoteCore
import Testing

// The auxiliary types are from Apple's ev_keymap.h. The virtual key codes are
// from HIToolbox's Events.h and the physical positions from Apple's keyboard guide.
@Test(arguments: [
    (3, 0x7A, "F1"), (2, 0x78, "F2"), (22, 0x60, "F5"), (21, 0x61, "F6"),
    (18, 0x62, "F7"), (20, 0x62, "F7"), (16, 0x64, "F8"), (17, 0x65, "F9"), (19, 0x65, "F9"),
    (7, 0x6D, "F10"), (1, 0x67, "F11"), (0, 0x6F, "F12"),
] as [(Int, CGKeyCode, String)], [true, false])
@MainActor func appleTopRowUsesTheSamePhysicalCodeInBothModes(
    key: (auxiliaryType: Int, virtualKey: CGKeyCode, code: String), isDown: Bool
) throws {
    let state = isDown ? 0x0A01 : 0x0B00
    let auxiliary = try #require(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                                                   timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                                   data1: (key.auxiliaryType << 16) | state, data2: -1)?.cgEvent)
    let standard = try #require(CGEvent(keyboardEventSource: nil, virtualKey: key.virtualKey, keyDown: isDown))
    standard.setIntegerValueField(.keyboardEventAutorepeat, value: isDown ? 1 : 0)

    for event in [auxiliary, standard] {
        let input = try #require(QuartzKeyboardEventTap.keyEvent(for: event.type, event))
        #expect(input.key?.code == key.code)
        #expect(input.key?.macOSKey == nil)
        #expect(input.isDown == isDown)
        #expect(input.isRepeat == isDown)
    }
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
        let input = try #require(QuartzKeyboardEventTap.keyEvent(for: event.type, event))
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
    let input = try #require(QuartzKeyboardEventTap.keyEvent(for: escape.type, escape))
    #expect(input.key?.code == "Escape")
    #expect(input.hasCaptureShortcutModifiers == matches)
}

@Test(arguments: [true, false])
@MainActor func quartzPreservesUnidentifiedAuxiliaryAndVirtualKeys(isDown: Bool) throws {
    let state = isDown ? 0x0A00 : 0x0B00
    let illuminationToggle = try #require(NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                                            modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                            context: nil, subtype: 8,
                                                            data1: (23 << 16) | state, data2: -1)?.cgEvent)
    let vendorKey = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 200, keyDown: isDown))
    let events: [(CGEvent, PhysicalKey.MacOSKey)] = [
        (illuminationToggle, .init(.auxiliary, 23)), (vendorKey, .init(.virtual, 200)),
    ]
    for (event, nativeKey) in events {
        let input = try #require(QuartzKeyboardEventTap.keyEvent(for: event.type, event))
        #expect(input.key?.code == "Unidentified")
        #expect(input.key?.macOSKey == nativeKey)
        #expect(input.isDown == isDown)
    }
}
