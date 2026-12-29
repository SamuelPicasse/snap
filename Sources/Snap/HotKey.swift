import Carbon

/// Global hotkey via Carbon's RegisterEventHotKey (still the only no-permission way on macOS).
final class HotKey {
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false
    private var ref: EventHotKeyRef?
    private let registered: Bool
    private let keyCode: UInt32
    private let modifiers: UInt32

    /// Whether pressing it reaches Snap. Registering succeeds even when macOS uses the same shortcut
    /// itself (and then wins), so check its own list too. Always current: the user can change it any time.
    var works: Bool {
        guard registered else { return false }
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let keys = list?.takeRetainedValue() as? [[String: Any]] else { return true }
        return !keys.contains {
            $0[kHISymbolicHotKeyEnabled as String] as? Bool == true
                && $0[kHISymbolicHotKeyCode as String] as? Int == Int(keyCode)
                && ($0[kHISymbolicHotKeyModifiers as String] as? Int ?? 0) & (cmdKey | shiftKey | optionKey | controlKey) == Int(modifiers)
        }
    }

    init(keyCode: UInt32, modifiers: UInt32, id: UInt32, handler: @escaping () -> Void) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        HotKey.installHandlerOnce()
        HotKey.handlers[id] = handler
        let hotKeyID = EventHotKeyID(signature: OSType(0x534E_4150), id: id) // 'SNAP'
        registered = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
    }

    private static func installHandlerOnce() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            HotKey.handlers[hotKeyID.id]?()
            return noErr
        }, 1, &spec, nil, nil)
    }
}
