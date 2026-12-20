import AppKit
import TabPanesCore

/// A button that shows a shortcut and, when clicked, records a new one.
///
/// Recording is the whole reason `HotkeyManager.suspend()` exists: our chords are
/// registered with Carbon and are dispatched ahead of the key event, so while they
/// are live a chord that is already bound fires its action instead of reaching
/// this view. The owner suspends and resumes around `onRecordingChanged`.
final class HotkeyRecorderButton: NSButton {
    /// A recorded chord. Returning false rejects it and keeps recording — the
    /// owner supplies the reason it was rejected.
    var onRecord: ((UInt32, CarbonModifiers, String) -> Bool)?
    var onClear: (() -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?

    private(set) var isRecording = false
    private var restingTitle = "—"

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(beginRecording)
        alignment = .center
        font = .systemFont(ofSize: 12)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The shortcut to show when not recording.
    func setShortcut(_ label: String) {
        restingTitle = label
        if !isRecording { title = label }
    }

    override var acceptsFirstResponder: Bool { true }

    @objc private func beginRecording() {
        guard !isRecording else {
            endRecording()
            return
        }
        isRecording = true
        title = "Type a shortcut…"
        window?.makeFirstResponder(self)
        onRecordingChanged?(true)
    }

    private func endRecording() {
        guard isRecording else { return }
        isRecording = false
        title = restingTitle
        onRecordingChanged?(false)
    }

    override func resignFirstResponder() -> Bool {
        // Clicking elsewhere abandons the recording rather than leaving the row
        // waiting for a keystroke that is now going somewhere else.
        endRecording()
        return super.resignFirstResponder()
    }

    /// The window runs its key-equivalent pass over the whole view tree *before*
    /// the first responder is offered `keyDown`, so without this any other control
    /// that claims the chord — a menu key equivalent, the default button, one of
    /// the Clear buttons — takes it and the recorder never sees the keystroke.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else { return super.performKeyEquivalent(with: event) }
        handle(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        handle(event)
    }

    /// Modifier-only presses are not a chord; swallow them so the recorder does
    /// not flicker while the user is still reaching for the key.
    override func flagsChanged(with event: NSEvent) {
        if !isRecording { super.flagsChanged(with: event) }
    }

    private func handle(_ event: NSEvent) {
        let keyCode = UInt32(event.keyCode)
        // Escape cancels; Delete and Backspace clear. Neither is offered as a
        // recordable chord, which is a small price for two obvious gestures.
        if keyCode == 53 {
            endRecording()
            return
        }
        if keyCode == 51 || keyCode == 117 {
            onClear?()
            endRecording()
            return
        }
        let modifiers = CarbonModifiers(event.modifierFlags)
        if onRecord?(keyCode, modifiers, Self.label(for: event)) == true {
            endRecording()
        }
    }

    /// What the key produced, so a non-US layout is labelled with the character
    /// the user actually pressed rather than whatever the US table says key 12 is.
    ///
    /// `charactersIgnoringModifiers` is not a name for every key, though: arrows,
    /// F-keys and Home/End arrive as private-use scalars and Return/Tab/Escape as
    /// control characters. Those fall back to the static table, where they are
    /// layout-independent anyway.
    static func label(for event: NSEvent) -> String {
        let keyCode = UInt32(event.keyCode)
        guard let characters = event.charactersIgnoringModifiers,
              let scalar = characters.unicodeScalars.first,
              scalar.value > 0x20, scalar.value != 0x7F, scalar.value < 0xF700 else {
            return KeyCode.label(for: keyCode)
        }
        return characters.uppercased()
    }
}
