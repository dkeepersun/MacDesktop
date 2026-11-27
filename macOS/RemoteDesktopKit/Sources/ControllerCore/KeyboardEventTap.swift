import ApplicationServices
import IOKit
import IOKit.hid
import RemoteCore

public struct ControllerKeyEvent: Sendable {
    public let key: PhysicalKey?
    public let isDown: Bool
    public let isRepeat: Bool
    public let hasCaptureShortcutModifiers: Bool

    public init(key: PhysicalKey?, isDown: Bool, isRepeat: Bool, hasCaptureShortcutModifiers: Bool = false) {
        self.key = key
        self.isDown = isDown
        self.isRepeat = isRepeat
        self.hasCaptureShortcutModifiers = hasCaptureShortcutModifiers
    }
}

@MainActor public protocol KeyboardEventTap: AnyObject {
    func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor () -> Void
    ) -> Bool
    func stop()
    func cancelCapturedMediaKeys() -> Set<PhysicalKey>
}

public extension KeyboardEventTap {
    func cancelCapturedMediaKeys() -> Set<PhysicalKey> { [] }
}

@MainActor public final class QuartzKeyboardEventTap: KeyboardEventTap {
    // Quartz's undocumented HID sender field contains an IORegistry entry ID when available.
    nonisolated private static let hidSenderField = CGEventField(rawValue: 87)
    // The Apple top-row position identifies the action across auxiliary and virtual formats.
    nonisolated private static let virtualMediaActions: [PhysicalKey: PhysicalKey] = [
        "F7": "F7", "F8": "F8", "F9": "F9", "F10": "F10", "F11": "F11", "F12": "F12",
        "AudioVolumeMute": "F10", "AudioVolumeDown": "F11", "AudioVolumeUp": "F12",
    ]

    private enum NativeKeyEvent: Sendable {
        case key(ControllerKeyEvent)
        case media(MediaTransition)
    }

    private struct MediaAction: Equatable, Sendable {
        enum Format: Equatable, Sendable { case auxiliary, virtual }
        let format: Format
        let fallbackKey: PhysicalKey
        let dedicatedKey: PhysicalKey?
    }

    private struct MediaTransition: Sendable {
        let action: MediaAction
        let sender: UInt64
        let isDown: Bool
        let isRepeat: Bool
    }

    private struct MediaPress {
        enum State { case pending, captured, local, cancelled }
        let action: MediaAction
        var state = State.pending
    }

    private let lookupSender: (UInt64) -> (vendorID: Int?, builtIn: Bool)
    private var heldMediaKeys: [PhysicalKey: MediaPress] = [:]
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var receive: (@MainActor (ControllerKeyEvent) -> Bool)?
    private var interrupt: (@MainActor () -> Void)?

    public convenience init() { self.init(lookupSender: Self.hidSenderProperties) }

    package init(lookupSender: @escaping (UInt64) -> (vendorID: Int?, builtIn: Bool)) {
        self.lookupSender = lookupSender
    }

    isolated deinit { stop() }

    public func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor () -> Void
    ) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let mediaMask = CGEventMask(1) << KeyboardMediaEvent.eventType
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(mediaMask) {
            $0 | (1 << $1.rawValue)
        }
        func makeTap(at location: CGEventTapLocation) -> CFMachPort? {
            CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                              eventsOfInterest: mask, callback: Self.callback,
                              userInfo: Unmanaged.passUnretained(self).toOpaque())
        }
        guard let port = makeTap(at: .cghidEventTap) ?? makeTap(at: .cgSessionEventTap),
              let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return false }

        self.port = port
        self.source = source
        receive = receiving
        interrupt = interrupted
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    public func stop() {
        if let port { CFMachPortInvalidate(port) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        port = nil
        source = nil
        receive = nil
        interrupt = nil
        heldMediaKeys.removeAll()
    }

    public func cancelCapturedMediaKeys() -> Set<PhysicalKey> {
        var keys: Set<PhysicalKey> = []
        for (key, press) in heldMediaKeys where press.state == .pending || press.state == .captured {
            heldMediaKeys[key]?.state = .cancelled
            keys.insert(key)
        }
        return keys
    }

    private static let callback: CGEventTapCallBack = { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let tap = Unmanaged<QuartzKeyboardEventTap>.fromOpaque(context).takeUnretainedValue()
        // The tap's source is installed on the main run loop.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            MainActor.assumeIsolated { tap.interrupt?() }
            return Unmanaged.passUnretained(event)
        }
        let suppress = tap.handleKeyEvent(event) { tap.receive?($0) ?? false }
        return suppress ? nil : Unmanaged.passUnretained(event)
    }

    nonisolated package func handleKeyEvent(
        _ event: CGEvent, receiving: @MainActor (ControllerKeyEvent) -> Bool
    ) -> Bool {
        let type = event.type
        guard let native = Self.decodeKeyEvent(for: type, event) else { return false }
        return MainActor.assumeIsolated {
            handle(native, type: type, receiving: receiving)
        }
    }

    private func handle(
        _ native: NativeKeyEvent, type: CGEventType, receiving: @MainActor (ControllerKeyEvent) -> Bool
    ) -> Bool {
        switch native {
        case .key(let input):
            let suppressed = receiving(input)
            if suppressed, type == .flagsChanged, input.key?.code == "CapsLock" {
                // Quartz reports the lock transition without a corresponding physical key-up.
                _ = receiving(ControllerKeyEvent(key: input.key, isDown: false, isRepeat: false))
            }
            return suppressed
        case .media(let media):
            return handleMediaKey(media, receiving: receiving)
        }
    }

    private func handleMediaKey(
        _ media: MediaTransition, receiving: @MainActor (ControllerKeyEvent) -> Bool
    ) -> Bool {
        let action = media.action
        let exactKey = heldMediaKeys.first { $0.value.action == action }?.key
        if media.isDown, !media.isRepeat {
            if let exactKey, let press = heldMediaKeys[exactKey] {
                if press.state != .cancelled { return press.state != .local }
                heldMediaKeys.removeValue(forKey: exactKey)
            }

            let key: PhysicalKey
            if let dedicated = action.dedicatedKey, usesDedicatedMediaKeys(media.sender) {
                key = dedicated
            } else {
                key = action.fallbackKey
            }
            if let press = heldMediaKeys[key], press.state != .cancelled {
                return press.state != .local
            }
            heldMediaKeys[key] = MediaPress(action: action)
            let captured = receiving(ControllerKeyEvent(key: key, isDown: true, isRepeat: false))
            // A cancellation during the callback can already have ended capture of this press.
            if heldMediaKeys[key]?.state == .pending {
                heldMediaKeys[key]?.state = captured ? .captured : .local
            }
            return captured
        }

        func alternateFormatKey(_ key: PhysicalKey?) -> PhysicalKey? {
            guard let key, let press = heldMediaKeys[key], press.action.format != action.format else { return nil }
            return key
        }
        // Prefer the original native action. The virtual format can identify dedicated volume directly.
        guard let key = exactKey ?? alternateFormatKey(action.dedicatedKey) ?? alternateFormatKey(action.fallbackKey),
              let press = heldMediaKeys[key] else { return false }
        if !media.isDown { heldMediaKeys.removeValue(forKey: key) }
        switch press.state {
        case .captured:
            _ = receiving(ControllerKeyEvent(key: key, isDown: media.isDown, isRepeat: media.isRepeat))
            return true
        case .cancelled:
            return true
        case .pending, .local:
            return false
        }
    }

    nonisolated private static func decodeKeyEvent(for type: CGEventType, _ event: CGEvent) -> NativeKeyEvent? {
        if type.rawValue == KeyboardMediaEvent.eventType {
            guard let media = KeyboardMediaEvent(cgEvent: event) else { return nil }
            let fallback = media.fallbackKey
            guard let dedicated = media.dedicatedKey, dedicated != fallback else {
                return .key(ControllerKeyEvent(key: fallback, isDown: media.isDown, isRepeat: media.isRepeat))
            }
            let action = MediaAction(format: .auxiliary, fallbackKey: fallback, dedicatedKey: dedicated)
            return .media(MediaTransition(action: action, sender: hidSender(of: event),
                                          isDown: media.isDown, isRepeat: media.isRepeat))
        }

        guard let input = virtualKeyEvent(for: type, event) else { return nil }
        if let key = input.key, let fallback = virtualMediaActions[key] {
            let action = MediaAction(format: .virtual, fallbackKey: fallback, dedicatedKey: fallback == key ? nil : key)
            return .media(MediaTransition(action: action, sender: hidSender(of: event),
                                          isDown: input.isDown, isRepeat: input.isRepeat))
        }
        return .key(input)
    }

    nonisolated private static func hidSender(of event: CGEvent) -> UInt64 {
        hidSenderField.map { UInt64(bitPattern: event.getIntegerValueField($0)) } ?? 0
    }

    nonisolated private static func virtualKeyEvent(for type: CGEventType, _ event: CGEvent) -> ControllerKeyEvent? {
        guard let virtualKey = CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return nil }

        let flags = event.flags
        let code = KeyboardCode.code(for: virtualKey, keyboardType: event.getIntegerValueField(.keyboardEventKeyboardType))
        let key = code.map { PhysicalKey($0) } ?? PhysicalKey(macOSKey: .init(.virtual, virtualKey))
        switch type {
        case .keyDown, .keyUp:
            let shortcut: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
            return ControllerKeyEvent(key: key, isDown: type == .keyDown,
                                      isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                      hasCaptureShortcutModifiers: flags.intersection(
                                          shortcut.union([.maskShift, .maskSecondaryFn])
                                      ) == shortcut)
        case .flagsChanged where code == "CapsLock":
            return ControllerKeyEvent(key: key, isDown: true, isRepeat: false)
        case .flagsChanged:
            guard let modifier = KeyboardModifier.matching(virtualKey) else {
                return ControllerKeyEvent(key: nil, isDown: false, isRepeat: false)
            }
            return ControllerKeyEvent(key: key, isDown: flags.contains(modifier.deviceFlag), isRepeat: false)
        default:
            return nil
        }
    }

    private func usesDedicatedMediaKeys(_ sender: UInt64) -> Bool {
        guard sender != 0 else { return false }
        let properties = lookupSender(sender)
        guard !properties.builtIn, let vendorID = properties.vendorID, (1...0xFFFF).contains(vendorID) else {
            return false
        }
        // Apple USB and Bluetooth vendor IDs identify the vendor. Layouts can vary by model.
        return vendorID != 0x05AC && vendorID != 0x004C
    }

    private static func hidSenderProperties(_ sender: UInt64) -> (vendorID: Int?, builtIn: Bool) {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(sender))
        guard service != 0 else { return (nil, false) }
        defer { IOObjectRelease(service) }
        let vendor = IORegistryEntryCreateCFProperty(service, kIOHIDVendorIDKey as CFString, nil, 0)?.takeRetainedValue()
        let builtIn = IORegistryEntryCreateCFProperty(service, kIOHIDBuiltInKey as CFString, nil, 0)?.takeRetainedValue()
        return (vendor as? Int, builtIn as? Bool == true)
    }
}
