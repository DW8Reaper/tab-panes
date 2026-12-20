import AppKit

/// Synthetic keyboard and mouse events, and the marker that lets us recognise
/// our own.
///
/// **The marker is not cosmetic.** `DragMonitor` is a session-wide tap on
/// `leftMouseDown`/`Dragged`/`Up`, so a synthetic drag posted by
/// `WindowSpaceMover` looks exactly like the user dragging a window: without a
/// way to tell them apart, our own gesture would raise the drop-zone overlays and
/// then be committed as a drop on mouse-up. Every event we post carries
/// `marker` in `eventSourceUserData`, and the tap skips those.
///
/// Posting only works because this app is Accessibility-trusted. The same events
/// from an untrusted process are dropped silently, which is why a probe script
/// cannot verify anything keystroke-driven — see the testing notes in CLAUDE.md.
package enum SyntheticInput {
    /// Arbitrary, only has to be a value no real device would send.
    package static let marker: Int64 = 0x54504E31 // 'TPN1', as in the hotkey signature.

    package static func isOurs(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }

    private static var source: CGEventSource? {
        CGEventSource(stateID: .combinedSessionState)
    }

    /// One key down/up pair with exactly the given modifiers.
    ///
    /// The flags are assigned rather than combined, which is what makes this work
    /// while the user is still holding the chord that triggered us: the event
    /// carries the modifiers we ask for, not those plus whatever is physically
    /// down.
    package static func postKeystroke(keyCode: CGKeyCode, flags: CGEventFlags) {
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        for event in [down, up] {
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: marker)
        }
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    package static func postMouse(_ type: CGEventType, at pointAX: CGPoint) {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: pointAX,
            mouseButton: .left
        ) else { return }
        // Explicitly *no* modifiers. A desktop move is triggered from the palette,
        // whose own chord is `⌃⌥⇧⌘T`, and the user may well still be holding those
        // modifiers when the press goes out — as they would with any hotkey path — and a
        // click carrying `⌃` is a right-click on macOS (context menu instead of a
        // drag), and `⌘` changes title-bar drag semantics. Assigning the flags
        // replaces whatever the session state would have contributed.
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: .cghidEventTap)
    }

    /// Put the pointer somewhere without generating a drag. Used to park the
    /// cursor before a press, and to hand it back afterwards.
    package static func warpCursor(to pointAX: CGPoint) {
        CGWarpMouseCursorPosition(pointAX)
    }
}
