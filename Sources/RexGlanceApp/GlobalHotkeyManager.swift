import Carbon
import GlanceCore

@MainActor
final class GlobalHotkeyManager {
    private static let inboxID = EventHotKeyID(signature: 0x52455847, id: 1) // REXG
    private var registration: Registration?

    func register(_ spec: HotkeySpec, handler: @escaping @MainActor () -> Void) -> String? {
        unregister()
        guard spec.enabled else { return nil }
        guard spec.hasRequiredModifier else { return "Use at least one of Command, Control, or Option." }

        let registration = Registration(handler: handler)
        let target = GetApplicationEventTarget()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installStatus = InstallEventHandler(
            target, Self.handleEvent, 1, &eventType,
            Unmanaged.passUnretained(registration).toOpaque(), &registration.eventHandler
        )
        guard installStatus == noErr else {
            return "Could not install the global shortcut handler (OSStatus \(installStatus))."
        }
        let status = RegisterEventHotKey(spec.keyCode, spec.modifiers, Self.inboxID, target, 0, &registration.hotkey)
        guard status == noErr else {
            return "Could not register \(spec.displayString) (OSStatus \(status)). It may conflict with another shortcut."
        }
        self.registration = registration
        return nil
    }

    func unregister() {
        registration = nil
    }

    private static let handleEvent: EventHandlerUPP = { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var id = EventHotKeyID()
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &id
        )
        guard status == noErr else { return OSStatus(eventNotHandledErr) }
        let registration = Unmanaged<Registration>.fromOpaque(context).takeUnretainedValue()
        let handler = registration.handler

        // The application event target dispatches Carbon events on the main thread.
        return MainActor.assumeIsolated {
            guard id.signature == inboxID.signature, id.id == inboxID.id else { return OSStatus(eventNotHandledErr) }
            handler()
            return noErr
        }
    }

    private final class Registration {
        let handler: @MainActor () -> Void
        var eventHandler: EventHandlerRef?
        var hotkey: EventHotKeyRef?

        init(handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }

        deinit {
            if let hotkey { UnregisterEventHotKey(hotkey) }
            if let eventHandler { RemoveEventHandler(eventHandler) }
        }
    }
}
