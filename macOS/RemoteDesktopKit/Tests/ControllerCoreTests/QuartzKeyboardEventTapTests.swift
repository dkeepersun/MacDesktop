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

@MainActor private func releasedKeys(
    for event: CGEvent, through tap: QuartzKeyboardEventTap
) -> [PhysicalKey] {
    var keys: [PhysicalKey] = []
    let suppressed = tap.handleKeyEvent(event) { input in
        #expect(!input.isDown)
        if let key = input.key { keys.append(key) }
        return true
    }
    #expect(suppressed)
    return keys
}

@MainActor private func expectUnpairedReleaseToStayLocal(_ event: CGEvent, through tap: QuartzKeyboardEventTap) {
    #expect(!tap.handleKeyEvent(event) { _ in
        Issue.record("Unpaired media release was forwarded")
        return true
    })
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
        #expect(releasedKeys(for: up, through: tap) == ["F8"])
    }
}

@Test(arguments: [false, true])
@MainActor func aKnownExternalKeyboardKeepsItsFunctionAndDedicatedVolumeKeysSeparate(volumeHeld: Bool) throws {
    let sender: UInt64 = 0x1_0000_0100
    let tap = QuartzKeyboardEventTap { _ in (0x046D, false) }
    let volumeDown = try auxiliaryKeyEvent(action: 0x00, state: .down, sender: sender)
    let volumeUp = try auxiliaryKeyEvent(action: 0x00, state: .up, sender: sender)
    let functionDown = try virtualKeyEvent(code: 0x6F, isDown: true, sender: sender)
    let functionUp = try virtualKeyEvent(code: 0x6F, isDown: false, sender: sender)
    let key: PhysicalKey = volumeHeld ? "AudioVolumeUp" : "F12"
    #expect(try decodedKeyEvent(volumeHeld ? volumeDown : functionDown, through: tap).key == key)
    expectUnpairedReleaseToStayLocal(volumeHeld ? functionUp : volumeUp, through: tap)
    #expect(releasedKeys(for: volumeHeld ? volumeUp : functionUp, through: tap) == [key])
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

@Test(arguments: [false, true])
@MainActor func simultaneousAppleAndExternalPressesReleaseTheirOwnCodes(missingReleaseSender: Bool) throws {
    let apple: UInt64 = 0x1_0000_0110
    let external: UInt64 = 0x1_0000_0100
    let tap = QuartzKeyboardEventTap { $0 == apple ? (0x004C, false) : (0x046D, false) }
    let appleDown = try auxiliaryKeyEvent(action: 0x10, state: .down, sender: apple)
    let mediaDown = try auxiliaryKeyEvent(action: 0x10, state: .down, sender: external)
    #expect(try decodedKeyEvent(appleDown, through: tap).key == "F8")
    #expect(try decodedKeyEvent(mediaDown, through: tap).key == "MediaPlayPause")

    let firstUp = try auxiliaryKeyEvent(action: 0x10, state: .up, sender: missingReleaseSender ? 0 : external)
    let released = releasedKeys(for: firstUp, through: tap)
    if missingReleaseSender {
        #expect(released == ["F8", "MediaPlayPause"])
    } else {
        #expect(released == ["MediaPlayPause"])
        let appleUp = try auxiliaryKeyEvent(action: 0x10, state: .up, sender: apple)
        #expect(try decodedKeyEvent(appleUp, through: tap).key == "F8")
    }
    expectUnpairedReleaseToStayLocal(firstUp, through: tap)
}

@Test @MainActor func senderlessRepeatKeepsAnUnambiguousCodeAcrossTwoHeldSenders() throws {
    let tap = QuartzKeyboardEventTap { _ in (0x05AC, false) }
    for sender: UInt64 in [0x1_0000_0110, 0x1_0000_0120] {
        let press = try auxiliaryKeyEvent(action: 0x10, state: .down, sender: sender)
        #expect(try decodedKeyEvent(press, through: tap).key == "F8")
    }
    let repeated = try decodedKeyEvent(auxiliaryKeyEvent(action: 0x10, state: .repeated), through: tap)
    #expect(repeated.key == "F8")
    #expect(repeated.isRepeat)
    let release = try decodedKeyEvent(auxiliaryKeyEvent(action: 0x10, state: .up), through: tap)
    #expect(release.key == "F8")
    #expect(!release.isDown)
}

@Test(arguments: [false, true])
@MainActor func aLocalMediaPressDoesNotEndOrExtendACapturedPress(localReleasesFirst: Bool) throws {
    let local: UInt64 = 0x1_0000_0100
    let captured: UInt64 = 0x1_0000_0110
    let tap = QuartzKeyboardEventTap { _ in (0x046D, false) }
    let localDown = try auxiliaryKeyEvent(action: 0x00, state: .down, sender: local)
    #expect(!tap.handleKeyEvent(localDown) { _ in false })

    let capturedDown = try auxiliaryKeyEvent(action: 0x00, state: .down, sender: captured)
    #expect(try decodedKeyEvent(capturedDown, through: tap).key == "AudioVolumeUp")

    let localRepeat = try auxiliaryKeyEvent(action: 0x00, state: .repeated, sender: local)
    let localUp = try auxiliaryKeyEvent(action: 0x00, state: .up, sender: local)
    let capturedUp = try auxiliaryKeyEvent(action: 0x00, state: .up, sender: captured)
    if !localReleasesFirst {
        #expect(try decodedKeyEvent(capturedUp, through: tap).key == "AudioVolumeUp")
    }
    for event in [localRepeat, localUp] {
        #expect(!tap.handleKeyEvent(event) { _ in
            Issue.record("A locally held media key was forwarded")
            return true
        })
    }
    if localReleasesFirst {
        #expect(try decodedKeyEvent(capturedUp, through: tap).key == "AudioVolumeUp")
    }
}

@Test @MainActor func anUnclassifiedSenderReleasesOnlyItsOwnPressWhenItsIdentifierIsAvailable() throws {
    let external: UInt64 = 0x1_0000_0100
    let unclassified: UInt64 = 0x1_0000_0120
    let tap = QuartzKeyboardEventTap { $0 == external ? (0x046D, false) : (nil, false) }
    let transitions: [(AuxiliaryKeyState, UInt64, String)] = [
        (.down, external, "MediaPlayPause"), (.down, unclassified, "F8"),
        (.up, unclassified, "F8"), (.up, external, "MediaPlayPause"),
    ]
    for (state, sender, code) in transitions {
        let event = try auxiliaryKeyEvent(action: 0x10, state: state, sender: sender)
        #expect(try decodedKeyEvent(event, through: tap).key == PhysicalKey(code))
    }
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

@Test @MainActor func anAmbiguousTrackReleaseClearsPressesUsingEitherNativeAction() throws {
    let external: UInt64 = 0x1_0000_0100
    let apple: UInt64 = 0x1_0000_0110
    let tap = QuartzKeyboardEventTap { $0 == apple ? (0x05AC, false) : (0x046D, false) }
    let appleDown = try auxiliaryKeyEvent(action: 0x13, state: .down, sender: apple)
    let externalDown = try auxiliaryKeyEvent(action: 0x11, state: .down, sender: external)
    #expect(try decodedKeyEvent(appleDown, through: tap).key == "F9")
    #expect(try decodedKeyEvent(externalDown, through: tap).key == "MediaTrackNext")

    let ambiguousUp = try auxiliaryKeyEvent(action: 0x11, state: .up)
    #expect(releasedKeys(for: ambiguousUp, through: tap) == ["F9", "MediaTrackNext"])

    let externalUp = try auxiliaryKeyEvent(action: 0x11, state: .up, sender: external)
    expectUnpairedReleaseToStayLocal(externalUp, through: tap)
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
