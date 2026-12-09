#if os(macOS)
import Carbon.HIToolbox
import Foundation

public enum CambroGlobalHotKey: UInt32, CaseIterable, Sendable {
    case toggleRecording = 1 // Ctrl+Option+Cmd+R
    case regionCapture = 2   // Ctrl+Option+Cmd+A
    case dropMarker = 3      // Ctrl+Option+Cmd+M
    case saveReplay = 4      // Ctrl+Option+Cmd+S

    public var keyCode: UInt32 {
        switch self {
        case .toggleRecording: return UInt32(kVK_ANSI_R)
        case .regionCapture: return UInt32(kVK_ANSI_A)
        case .dropMarker: return UInt32(kVK_ANSI_M)
        case .saveReplay: return UInt32(kVK_ANSI_S)
        }
    }

    public var modifiers: UInt32 {
        UInt32(cmdKey | optionKey | controlKey)
    }

    public var displayShortcut: String {
        switch self {
        case .toggleRecording: return "⌃⌥⌘R"
        case .regionCapture: return "⌃⌥⌘A"
        case .dropMarker: return "⌃⌥⌘M"
        case .saveReplay: return "⌃⌥⌘S"
        }
    }
}

/// System-wide global hotkeys via `Carbon.HIToolbox` (`RegisterEventHotKey`) — requires zero Accessibility TCC prompts.
public final class GlobalHotKeyManager {
    private static let signature: OSType = 0x434D4252 // 'CMBR'

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let onTrigger: (CambroGlobalHotKey) -> Void

    public init(onTrigger: @escaping (CambroGlobalHotKey) -> Void) {
        self.onTrigger = onTrigger
        install()
    }

    isolated deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    private func install() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let err = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard err == noErr,
                  hotKeyID.signature == GlobalHotKeyManager.signature,
                  let action = CambroGlobalHotKey(rawValue: hotKeyID.id) else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                manager.onTrigger(action)
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )

        for action in CambroGlobalHotKey.allCases {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: Self.signature, id: action.rawValue)
            let status = RegisterEventHotKey(
                action.keyCode,
                action.modifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
            }
        }
    }
}
#endif
