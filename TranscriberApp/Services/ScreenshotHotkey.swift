import Carbon.HIToolbox
import Foundation
import TranscriberCore
import os

/// The screenshot shortcut (#209, §3.2): a Carbon hot key, registered only while a recording runs and released at its
/// end, so the combination belongs to Parley only then. Needs no permission (no event tap, no Accessibility). A
/// combination another app holds fails to register and is said in Settings, never retried in a loop.
@MainActor
final class ScreenshotHotkey {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var registered: ScreenshotShortcut?
    private let onPress: @MainActor () -> Void
    /// Whether the last registration failed (another app holds the combination).
    private(set) var registrationFailed = false

    /// "PRLY" — the hot key's signature.
    private static let signature: OSType = 0x5052_4C59

    init(onPress: @escaping @MainActor () -> Void) {
        self.onPress = onPress
    }

    func register(_ shortcut: ScreenshotShortcut) {
        guard registered != shortcut else { return }
        unregister()
        installHandlerIfNeeded()
        var flags: UInt32 = 0
        if shortcut.modifiers.contains(.command) { flags |= UInt32(cmdKey) }
        if shortcut.modifiers.contains(.option) { flags |= UInt32(optionKey) }
        if shortcut.modifiers.contains(.control) { flags |= UInt32(controlKey) }
        if shortcut.modifiers.contains(.shift) { flags |= UInt32(shiftKey) }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, flags, EventHotKeyID(signature: Self.signature, id: 1),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        registrationFailed = status != noErr
        if status == noErr {
            hotKey = ref
            registered = shortcut
            Logger.state.info("Screenshot shortcut registered")
        } else {
            Logger.state.error("Screenshot shortcut not registered: \(status, privacy: .public) (another app may hold it)")
        }
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        registered = nil
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context -> OSStatus in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard id.signature == ScreenshotHotkey.signature else { return OSStatus(eventNotHandledErr) }
            let hotkey = Unmanaged<ScreenshotHotkey>.fromOpaque(context).takeUnretainedValue()
            // Carbon calls on the main thread; the press is taken off it by the controller.
            MainActor.assumeIsolated { hotkey.onPress() }
            return noErr
        }, 1, &spec, context, &handler)
    }
}
