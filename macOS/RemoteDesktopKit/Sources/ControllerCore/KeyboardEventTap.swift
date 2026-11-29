import ApplicationServices
import RemoteCore

/// The「会话」menu's ⌃⌘ shortcuts, which stay with the controller even while the keyboard is captured.
public enum SessionLocalShortcut: String, Sendable {
    case fullScreen = "f"
    case disconnect = "x"
    case statistics = "i"
    case clipboardSync = "c"
    case originalSize = "o"

    public init?(physicalCode: String, flags: CGEventFlags) {
        let modifiers: CGEventFlags = [.maskControl, .maskCommand, .maskAlternate, .maskShift, .maskSecondaryFn]
        guard flags.intersection(modifiers) == [.maskControl, .maskCommand], physicalCode.hasPrefix("Key") else {
            return nil
        }
        self.init(rawValue: physicalCode.dropFirst(3).lowercased())
    }
}

public struct ControllerKeyEvent: Sendable {
    public let key: PhysicalKey?
    public let isDown: Bool
    public let isRepeat: Bool
    public let hasCaptureShortcutModifiers: Bool
    public let sessionShortcut: SessionLocalShortcut?

    public init(key: PhysicalKey?, isDown: Bool, isRepeat: Bool, hasCaptureShortcutModifiers: Bool = false,
                sessionShortcut: SessionLocalShortcut? = nil) {
        self.key = key
        self.isDown = isDown
        self.isRepeat = isRepeat
        self.hasCaptureShortcutModifiers = hasCaptureShortcutModifiers
        self.sessionShortcut = sessionShortcut
    }
}

public enum KeyboardEventTapInterruption: String, CaseIterable, Sendable {
    case tapDisabledByTimeout, tapDisabledByUserInput
}

@MainActor public protocol KeyboardEventTap: AnyObject {
    func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor (KeyboardEventTapInterruption) -> Void
    ) -> Bool
    func stop()
}

@MainActor public final class QuartzKeyboardEventTap: KeyboardEventTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var receive: (@MainActor (ControllerKeyEvent) -> Bool)?
    private var interrupt: (@MainActor (KeyboardEventTapInterruption) -> Void)?

    public init() {}

    isolated deinit { stop() }

    public func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor (KeyboardEventTapInterruption) -> Void
    ) -> Bool {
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
    }

    private static let callback: CGEventTapCallBack = { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let tap = Unmanaged<QuartzKeyboardEventTap>.fromOpaque(context).takeUnretainedValue()
        // The tap's source is installed on the main run loop.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let reason: KeyboardEventTapInterruption = type == .tapDisabledByTimeout
                ? .tapDisabledByTimeout : .tapDisabledByUserInput
            MainActor.assumeIsolated { tap.interrupt?(reason) }
            return Unmanaged.passUnretained(event)
        }
        guard let input = keyEvent(for: type, event) else { return Unmanaged.passUnretained(event) }
        let suppress = MainActor.assumeIsolated {
            guard let receive = tap.receive else { return false }
            let suppressed = receive(input)
            if suppressed, type == .flagsChanged, input.key?.code == "CapsLock" {
                // Quartz reports the lock transition without a corresponding physical key-up.
                _ = receive(ControllerKeyEvent(key: input.key, isDown: false, isRepeat: false))
            }
            return suppressed
        }
        return suppress ? nil : Unmanaged.passUnretained(event)
    }

    nonisolated package static func keyEvent(for type: CGEventType, _ event: CGEvent) -> ControllerKeyEvent? {
        if type.rawValue == KeyboardMediaEvent.eventType {
            guard let media = KeyboardMediaEvent(cgEvent: event) else { return nil }
            return ControllerKeyEvent(key: media.key, isDown: media.isDown, isRepeat: media.isRepeat)
        }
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
                                      ) == shortcut,
                                      sessionShortcut: SessionLocalShortcut(physicalCode: key.code, flags: flags))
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
}
