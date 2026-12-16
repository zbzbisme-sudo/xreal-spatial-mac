import Cocoa
import Carbon.HIToolbox

enum HotkeyAction: UInt32 {
    case recenter = 1
    case modeMainScreen = 2
    case modeExtended16x9 = 3
    case modeUltrawide21x9 = 4
    case modePassthrough2D = 5
    case cycleTrackingMode = 6
    case scaleUp = 7
    case scaleDown = 8
    case closer = 9
    case farther = 10
}

/// System-wide global hotkeys via Carbon `RegisterEventHotKey` (requires zero Accessibility permissions).
final class GlobalHotkeyManager {
    private static let signature: OSType = 0x5852_5350 // 'XRSP'
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    var onAction: ((HotkeyAction) -> Void)?

    func registerAll() {
        unregisterAll()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event = event, let userData = userData else { return OSStatus(eventNotHandledErr) }
                var hkID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                if status == noErr, hkID.signature == GlobalHotkeyManager.signature,
                   let action = HotkeyAction(rawValue: hkID.id) {
                    let mgr = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                    DispatchQueue.main.async {
                        mgr.onAction?(action)
                    }
                    return noErr
                }
                return OSStatus(eventNotHandledErr)
            },
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )

        let mods = UInt32(cmdKey | optionKey) // ⌥⌘
        bind(keyCode: kVK_ANSI_R, modifiers: mods, action: .recenter)
        bind(keyCode: kVK_ANSI_1, modifiers: mods, action: .modeMainScreen)
        bind(keyCode: kVK_ANSI_2, modifiers: mods, action: .modeExtended16x9)
        bind(keyCode: kVK_ANSI_3, modifiers: mods, action: .modeUltrawide21x9)
        bind(keyCode: kVK_ANSI_0, modifiers: mods, action: .modePassthrough2D)
        bind(keyCode: kVK_ANSI_F, modifiers: mods, action: .cycleTrackingMode)
        bind(keyCode: kVK_ANSI_Equal, modifiers: mods, action: .scaleUp)
        bind(keyCode: kVK_ANSI_Minus, modifiers: mods, action: .scaleDown)
        bind(keyCode: kVK_ANSI_LeftBracket, modifiers: mods, action: .closer)
        bind(keyCode: kVK_ANSI_RightBracket, modifiers: mods, action: .farther)
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func bind(keyCode: Int, modifiers: UInt32, action: HotkeyAction) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        if RegisterEventHotKey(UInt32(keyCode), modifiers, hkID, GetApplicationEventTarget(), 0, &ref) == noErr,
           let ref = ref {
            hotKeyRefs.append(ref)
        }
    }

    deinit {
        unregisterAll()
    }
}
