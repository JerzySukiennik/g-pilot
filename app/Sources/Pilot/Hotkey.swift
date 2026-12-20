// G-Pilot: global shortcuts. ⌃⌥Space summons Pilot, ⌃⌥V starts or stops listening, ⌃⌥D starts or stops drawing.
import Carbon

final class Hotkey {
    nonisolated(unsafe) private static var actions: [UInt32: () -> Void] = [:]
    nonisolated(unsafe) private static var installed = false
    private var ref: EventHotKeyRef?

    init(id: UInt32, key: Int, modifiers: Int = controlKey | optionKey, _ action: @escaping () -> Void) {
        Hotkey.actions[id] = action
        if !Hotkey.installed {
            Hotkey.installed = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &hk)
                let id = hk.id
                DispatchQueue.main.async { Hotkey.actions[id]?() }
                return noErr
            }, 1, &spec, nil, nil)
        }
        let hid = EventHotKeyID(signature: OSType(0x4750_4C54), id: id)
        RegisterEventHotKey(UInt32(key), UInt32(modifiers), hid, GetApplicationEventTarget(), 0, &ref)
    }

    /// The original ⌃⌥Space shortcut.
    convenience init(_ action: @escaping () -> Void) {
        self.init(id: 1, key: kVK_Space, action)
    }
}
