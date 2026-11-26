import AppKit
import CoreGraphics
import RemoteCore
import Testing

@Test(arguments: [
    (0x00, "KeyA"), (0x10, "KeyY"), (0x06, "KeyZ"),
    (0x1D, "Digit0"), (0x12, "Digit1"), (0x19, "Digit9"),
    (0x2A, "Backslash"), (0x29, "Semicolon"), (0x32, "Backquote"), (0x0A, "IntlBackslash"),
    (0x5D, "IntlYen"), (0x5E, "IntlRo"), (0x4C, "NumpadEnter"),
    (0x72, "Insert"),
    (0x7B, "ArrowLeft"), (0x7C, "ArrowRight"), (0x7D, "ArrowDown"), (0x7E, "ArrowUp"),
    (0x7A, "F1"), (0x6F, "F12"), (0x5A, "F20"),
    (0x37, "MetaLeft"), (0x36, "MetaRight"), (0x38, "ShiftLeft"), (0x3C, "ShiftRight"),
    (0x3A, "AltLeft"), (0x3D, "AltRight"), (0x3B, "ControlLeft"), (0x3E, "ControlRight"),
    (0x39, "CapsLock"), (0x3F, "Fn"),
] as [(CGKeyCode, String)])
func physicalKeysMapBothWays(virtualKey: CGKeyCode, code: String) {
    #expect(KeyboardCode.code(for: virtualKey) == code)
    #expect(KeyboardCode.virtualKey(for: code) == virtualKey)
}

@Test func isoKeyboardUsesPhysicalPositionsForGraveAndSection() {
    #expect(KeyboardCode.code(for: 0x0A, isoKeyboard: true) == "Backquote")
    #expect(KeyboardCode.virtualKey(for: "Backquote", isoKeyboard: true) == 0x0A)
    #expect(KeyboardCode.code(for: 0x32, isoKeyboard: true) == "IntlBackslash")
    #expect(KeyboardCode.virtualKey(for: "IntlBackslash", isoKeyboard: true) == 0x32)
}

@Test func unmappedKeysHaveNoFallbackVirtualKey() {
    #expect(KeyboardCode.code(for: 0xFFFF) == nil)
    #expect(KeyboardCode.virtualKey(for: "F24") == nil)
}

@Test(arguments: [(true, true, 0x100A01), (false, false, 0x100B00)])
func dedicatedMediaPlaybackUsesQuartzAuxiliaryButtonFields(isDown: Bool, isRepeat: Bool, data: Int) throws {
    let keyType = try #require(KeyboardMediaEvent.keyType(for: "MediaPlayPause"))
    let quartz = try #require(KeyboardMediaEvent.makeEvent(keyType: keyType, isDown: isDown,
                                                            isRepeat: isRepeat, flags: []))
    let event = try #require(NSEvent(cgEvent: quartz))
    #expect(event.type == .systemDefined)
    #expect(event.subtype.rawValue == 8)
    #expect(event.data1 == data)
    #expect(event.data2 == -1)
}
