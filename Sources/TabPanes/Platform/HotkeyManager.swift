import AppKit
import Carbon.HIToolbox
import TabPanesCore

/// Global hotkeys via Carbon's `RegisterEventHotKey`.
///
/// Chosen over a keyboard `CGEventTap` deliberately: it is lighter (the kernel
/// dispatches only our chords instead of every keystroke), it cannot be
/// throttled and disabled the way a slow tap can, and it does not put this app
/// in the path of every key the user types.
final class HotkeyManager {
    private struct Registration {
        let reference: EventHotKeyRef
        let binding: HotkeyBinding
    }

    private var registrations: [UInt32: Registration] = [:]
    private var nextID: UInt32 = 1
    private var eventHandler: EventHandlerRef?
    /// The last set handed to `register`, so `resume` can put it back.
    private var lastRegistered: [HotkeyBinding] = []
    /// True while a shortcut is being recorded.
    private(set) var isSuspended = false

    /// Bindings that could not be registered — almost always because another app
    /// already owns the chord. Surfaced in diagnostics.
    private(set) var conflicts: [HotkeyBinding] = []

    var onAction: ((HotkeyAction) -> Void)?

    private static let signature: OSType = 0x54504E31 // 'TPN1'

    init() {
        installHandler()
    }

    isolated deinit {
        unregisterAll()
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    // MARK: - Registration

    func register(_ bindings: [HotkeyBinding]) {
        lastRegistered = bindings
        unregisterAll()
        conflicts = []
        guard !isSuspended else { return }
        for binding in bindings {
            // A cleared shortcut is a deliberate choice, not a failure: nothing to
            // register and nothing to report as a conflict.
            guard let keyCode = binding.keyCode else { continue }
            let identifier = nextID
            nextID += 1
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: identifier)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(
                keyCode,
                binding.modifiers.rawValue,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &reference
            )
            guard status == noErr, let reference else {
                conflicts.append(binding)
                appLog(Log.platform, "platform", "hotkey \(binding.shortcutLabel) unavailable (\(binding.action)) — status \(status)")
                continue
            }
            registrations[identifier] = Registration(reference: reference, binding: binding)
        }
        appLog(Log.platform, "platform", "registered \(registrations.count) hotkeys, \(conflicts.count) conflicts")
    }

    func unregisterAll() {
        for registration in registrations.values {
            UnregisterEventHotKey(registration.reference)
        }
        registrations.removeAll()
    }

    var activeBindings: [HotkeyBinding] { registrations.values.map(\.binding) }

    /// Stand down while the user records a shortcut.
    ///
    /// Without this, recording `⌃⌥←` — a chord that is currently bound — fires the
    /// action instead of reaching the recorder: Carbon hotkeys are dispatched by
    /// the window server ahead of the key event, so no view, first responder or
    /// `performKeyEquivalent` override can see the keystroke while we own it.
    func suspend() {
        guard !isSuspended else { return }
        isSuspended = true
        unregisterAll()
    }

    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        register(lastRegistered)
    }

    // MARK: - Carbon plumbing

    private func installHandler() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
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
                guard status == noErr else { return status }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                // Carbon dispatches application events on the main thread; asserted,
                // since a C callback carries no isolation of its own.
                MainActor.assumeIsolated { manager.handle(identifier: hotKeyID.id) }
                return noErr
            },
            1,
            &eventType,
            context,
            &eventHandler
        )
    }

    private func handle(identifier: UInt32) {
        guard let registration = registrations[identifier] else { return }
        onAction?(registration.binding.action)
    }
}
