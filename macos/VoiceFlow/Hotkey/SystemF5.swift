import Foundation
import Carbon.HIToolbox

/// A normal macOS shortcut for bare F5. Registration is non-exclusive.
/// The OS decides when to deliver it (including during secure text entry).
final class SystemF5 {
    private static let signature: OSType = 0x56464635 // VFF5
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let receive: (Bool, TimeInterval) -> Void

    init?(_ receive: @escaping (Bool, TimeInterval) -> Void) {
        self.receive = receive
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<SystemF5>.fromOpaque(context).takeUnretainedValue()
            return shortcut.handle(event)
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return nil }

        let id = EventHotKeyID(signature: Self.signature, id: 1)
        guard RegisterEventHotKey(UInt32(kVK_F5), 0, id, target, 0, &registration) == noErr else { return nil }
    }

    deinit {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }

    private func handle(_ event: EventRef) -> OSStatus {
        guard let edge = Self.decode(event) else { return OSStatus(eventNotHandledErr) }
        receive(edge.down, edge.time)
        return noErr
    }

    static func decode(_ event: EventRef) -> (down: Bool, time: TimeInterval)? {
        let kind = GetEventKind(event)
        guard GetEventClass(event) == kEventClassKeyboard,
              kind == kEventHotKeyPressed || kind == kEventHotKeyReleased else { return nil }
        var id = EventHotKeyID()
        let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard result == noErr, id.signature == signature, id.id == 1 else { return nil }
        // Audio startup may block the main loop. Preserve the physical duration.
        return (kind == kEventHotKeyPressed, GetEventTime(event))
    }
}
