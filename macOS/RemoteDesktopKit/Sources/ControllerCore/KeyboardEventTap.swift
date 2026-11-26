import ApplicationServices
import RemoteCore

public struct ControllerKeyEvent: Sendable {
    public let code: String?
    public let isDown: Bool
    public let isRepeat: Bool
    public let flags: CGEventFlags

    public init(code: String?, isDown: Bool, isRepeat: Bool, flags: CGEventFlags) {
        self.code = code
        self.isDown = isDown
        self.isRepeat = isRepeat
        self.flags = flags
    }
}

@MainActor public protocol KeyboardEventTap: AnyObject {
    func start(
        receiving: @escaping @MainActor (ControllerKeyEvent) -> Bool,
        interrupted: @escaping @MainActor () -> Void
    ) -> Bool
    func stop()
}

@MainActor public final class QuartzKeyboardEventTap: KeyboardEventTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var receive: (@MainActor (ControllerKeyEvent) -> Bool)?
    private var interrupt: (@MainActor () -> Void)?

    public init() {}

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
    }

    private static let callback: CGEventTapCallBack = { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let tap = Unmanaged<QuartzKeyboardEventTap>.fromOpaque(context).takeUnretainedValue()
        // The tap's source is installed on the main run loop.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            MainActor.assumeIsolated { tap.interrupt?() }
            return Unmanaged.passUnretained(event)
        }
        guard let input = keyEvent(for: type, event) else { return Unmanaged.passUnretained(event) }
        let suppress = MainActor.assumeIsolated {
            guard let receive = tap.receive else { return false }
            let suppressed = receive(input)
            if suppressed, type == .flagsChanged, input.code == "CapsLock" {
                // Quartz reports the lock transition without a corresponding physical key-up.
                _ = receive(ControllerKeyEvent(code: input.code, isDown: false, isRepeat: false, flags: input.flags))
            }
            return suppressed
        }
        return suppress ? nil : Unmanaged.passUnretained(event)
    }

    nonisolated private static func keyEvent(for type: CGEventType, _ event: CGEvent) -> ControllerKeyEvent? {
        if type.rawValue == KeyboardMediaEvent.eventType {
            guard let media = KeyboardMediaEvent(cgEvent: event) else { return nil }
            return ControllerKeyEvent(code: media.code, isDown: media.isDown, isRepeat: media.isRepeat,
                                      flags: event.flags)
        }
        guard let key = CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return nil }

        let flags = event.flags
        let isoKeyboard = KeyboardCode.isISO(keyboardType: event.getIntegerValueField(.keyboardEventKeyboardType))
        let code = KeyboardCode.code(for: key, isoKeyboard: isoKeyboard)
        switch type {
        case .keyDown, .keyUp:
            return ControllerKeyEvent(code: code, isDown: type == .keyDown,
                                      isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                      flags: flags)
        case .flagsChanged where code == "CapsLock":
            return ControllerKeyEvent(code: code, isDown: true, isRepeat: false, flags: flags)
        case .flagsChanged:
            guard let modifier = KeyboardModifier.matching(key) else { return nil }
            return ControllerKeyEvent(code: code, isDown: flags.contains(modifier.deviceFlag),
                                      isRepeat: false, flags: flags)
        default:
            return nil
        }
    }
}
