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
    nonisolated private static let virtualMediaCodes: Set<String> = [
        "F7", "F8", "F9", "F10", "F11", "F12",
        "AudioVolumeUp", "AudioVolumeDown", "AudioVolumeMute",
    ]

    private enum NativeKeyEvent: Sendable {
        case key(ControllerKeyEvent)
        case media(MediaTransition)
    }

    private enum MediaSender { case appleOrBuiltIn, external, unknown }

    private struct MediaTransition: Sendable {
        enum Action: Equatable, Sendable {
            case auxiliary(UInt16)
            case virtual(PhysicalKey)
        }

        let action: Action
        let alias: Action?
        let sender: UInt64
        let fallback: PhysicalKey
        let dedicated: PhysicalKey?
        let isDown: Bool
        let isRepeat: Bool

        func key(for source: MediaSender) -> PhysicalKey {
            if source == .external, let dedicated { return dedicated }
            return fallback
        }
    }

    private final class HeldMediaPress {
        enum State { case pending, local, captured, cancelled }

        let action: MediaTransition.Action
        let sender: UInt64
        let source: MediaSender
        let key: PhysicalKey
        var state = State.pending

        init(action: MediaTransition.Action, sender: UInt64, source: MediaSender, key: PhysicalKey) {
            self.action = action
            self.sender = sender
            self.source = source
            self.key = key
        }
    }

    private let lookupSender: (UInt64) -> (vendorID: Int?, builtIn: Bool)
    private var heldMediaKeys: [HeldMediaPress] = []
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
        for press in heldMediaKeys where press.state == .captured || press.state == .pending {
            press.state = .cancelled
            keys.insert(press.key)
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
        func receive(_ key: PhysicalKey?) -> Bool {
            receiving(ControllerKeyEvent(key: key, isDown: media.isDown, isRepeat: media.isRepeat))
        }

        let action = media.action
        let sender = media.sender
        let exact = heldMediaKeys.first { $0.action == action && $0.sender == sender }
        if media.isDown, !media.isRepeat {
            if let exact { return exact.state != .local }
            let source = mediaSender(sender)
            let key = media.key(for: source)
            let press = HeldMediaPress(action: action, sender: sender, source: source, key: key)
            heldMediaKeys.append(press)
            let captured = receive(key)
            if press.state == .pending { press.state = captured ? .captured : .local }
            return captured
        }

        func matchesAction(_ press: HeldMediaPress) -> Bool {
            press.action == action || press.action == media.alias
        }

        func matchesKey(_ press: HeldMediaPress) -> Bool {
            press.key == media.key(for: press.source) || (press.source == .unknown && press.key == media.dedicated)
        }

        func pressFromSender() -> HeldMediaPress? {
            exact ?? heldMediaKeys.first { $0.sender == sender && matchesAction($0) }
                ?? heldMediaKeys.first { $0.sender == sender && matchesKey($0) }
        }

        let matching: [HeldMediaPress]
        if sender != 0, let press = pressFromSender() {
            matching = [press]
        } else {
            let candidates = heldMediaKeys.filter { matchesAction($0) || matchesKey($0) }
            // An unidentified release clears every plausible press, including across native formats.
            if candidates.isEmpty || mediaSender(sender) == .unknown {
                matching = candidates
            } else {
                matching = candidates.filter { $0.source == .unknown }
            }
        }

        if media.isDown {
            if matching.contains(where: { $0.state == .cancelled }) { return true }
            guard matching.isEmpty || matching.contains(where: { $0.state == .captured }) else { return false }
            let keys = Set(matching.map(\.key))
            return receive(keys.count == 1 ? keys.first : nil)
        }

        let released = Set(matching.map(ObjectIdentifier.init))
        heldMediaKeys.removeAll { released.contains(ObjectIdentifier($0)) }
        let captured = matching.filter { $0.state == .captured }
        var keys = Set(captured.map(\.key))
        // The session holds one entry per code even if several native presses share it.
        keys.subtract(heldMediaKeys.lazy.filter { $0.state == .captured }.map(\.key))
        for press in captured where keys.remove(press.key) != nil {
            _ = receive(press.key)
        }
        return !captured.isEmpty || matching.contains { $0.state == .cancelled }
    }

    nonisolated private static func decodeKeyEvent(for type: CGEventType, _ event: CGEvent) -> NativeKeyEvent? {
        if type.rawValue == KeyboardMediaEvent.eventType {
            guard let media = KeyboardMediaEvent(cgEvent: event) else { return nil }
            let fallback = media.fallbackKey
            guard let dedicated = media.dedicatedKey, dedicated != fallback else {
                return .key(ControllerKeyEvent(key: fallback, isDown: media.isDown, isRepeat: media.isRepeat))
            }
            let alias = media.trackAlias.map(MediaTransition.Action.auxiliary)
            return .media(MediaTransition(action: .auxiliary(media.keyType), alias: alias, sender: hidSender(of: event),
                                          fallback: fallback, dedicated: dedicated, isDown: media.isDown,
                                          isRepeat: media.isRepeat))
        }

        guard let input = virtualKeyEvent(for: type, event) else { return nil }
        if let key = input.key, virtualMediaCodes.contains(key.code) {
            return .media(MediaTransition(action: .virtual(key), alias: nil, sender: hidSender(of: event),
                                          fallback: key, dedicated: nil, isDown: input.isDown, isRepeat: input.isRepeat))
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

    private func mediaSender(_ sender: UInt64) -> MediaSender {
        guard sender != 0 else { return .unknown }
        let properties = lookupSender(sender)
        if properties.builtIn { return .appleOrBuiltIn }
        guard let vendorID = properties.vendorID, (1...0xFFFF).contains(vendorID) else { return .unknown }
        // Apple USB and Bluetooth vendor IDs identify the vendor. Layouts can vary by model.
        return vendorID == 0x05AC || vendorID == 0x004C ? .appleOrBuiltIn : .external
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
