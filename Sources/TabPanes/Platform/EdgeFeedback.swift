import AppKit

/// "That went as far as it goes."
///
/// The directional shortcuts clamp rather than wrap — at the first desktop, the
/// last desktop, and at either end of the flat tab order. A silent no-op there
/// reads as a dropped keystroke, so it beeps instead.
///
/// Rate-limited because Carbon hotkeys auto-repeat while held (the reason
/// `SpaceSwitcher` coalesces at all), and an unthrottled beep on key-repeat is
/// unbearable.
enum EdgeFeedback {
    private static var lastBeep = Date.distantPast
    private static let interval: TimeInterval = 0.4

    static func beep() {
        guard Date().timeIntervalSince(lastBeep) > interval else { return }
        lastBeep = Date()
        NSSound.beep()
    }
}
