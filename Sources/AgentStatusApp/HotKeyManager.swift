import AgentStatusCore
import Carbon
import Foundation

enum HotkeyOrder: String, CaseIterable, Identifiable {
    case latestFirst
    case earliestFirst

    var id: String { rawValue }

    var label: String {
        switch self {
        case .latestFirst: return "Latest → Earliest"
        case .earliestFirst: return "Earliest → Latest"
        }
    }
}

/// Registers global macOS hotkeys via Carbon (`RegisterEventHotKey`), requiring no Accessibility permissions.
@MainActor
final class HotKeyManager {
    struct Binding: Equatable {
        let status: LightStatus
        let id: UInt32
        let keyCode: UInt32
        let modifiers: UInt32
        let displayShortcut: String
    }

    static let signature: OSType = 0x4147_5354 // 'AGST'
    static let defaultModifiers = UInt32(controlKey | optionKey | cmdKey)

    static let bindings: [Binding] = [
        Binding(
            status: .done, id: 1, keyCode: UInt32(kVK_ANSI_D), modifiers: defaultModifiers,
            displayShortcut: "⌃⌥⌘D"),
        Binding(
            status: .failed, id: 2, keyCode: UInt32(kVK_ANSI_F), modifiers: defaultModifiers,
            displayShortcut: "⌃⌥⌘F"),
        Binding(
            status: .question, id: 3, keyCode: UInt32(kVK_ANSI_Q), modifiers: defaultModifiers,
            displayShortcut: "⌃⌥⌘Q"),
        Binding(
            status: .approval, id: 4, keyCode: UInt32(kVK_ANSI_A), modifiers: defaultModifiers,
            displayShortcut: "⌃⌥⌘A"),
    ]

    private let onTrigger: (LightStatus) -> Void
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []

    var isActive: Bool {
        eventHandlerRef != nil && !hotKeyRefs.isEmpty
    }

    init(onTrigger: @escaping (LightStatus) -> Void) {
        self.onTrigger = onTrigger
    }

    static func status(forHotKeyID id: UInt32) -> LightStatus? {
        bindings.first(where: { $0.id == id })?.status
    }

    func start() {
        stop()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == HotKeyManager.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            let id = hotKeyID.id
            Task { @MainActor [weak manager] in
                manager?.handleHotKey(id: id)
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandlerRef
        )
        guard installStatus == noErr else {
            eventHandlerRef = nil
            fputs("Failed to install global hotkey handler (OSStatus \(installStatus))\n", stderr)
            return
        }

        for binding in Self.bindings {
            var hotKeyRef: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: binding.id)
            let regStatus = RegisterEventHotKey(
                binding.keyCode,
                binding.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
            if regStatus == noErr, let hotKeyRef {
                hotKeyRefs.append(hotKeyRef)
            } else {
                fputs(
                    "Failed to register hotkey \(binding.displayShortcut) (OSStatus \(regStatus))\n",
                    stderr
                )
            }
        }
    }

    func stop() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    func handleHotKey(id: UInt32) {
        guard let status = Self.status(forHotKeyID: id) else { return }
        onTrigger(status)
    }
}
