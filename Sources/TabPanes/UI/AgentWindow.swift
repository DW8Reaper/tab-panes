import AppKit

/// Ordinary titled windows — Settings, Diagnostics, the Inspector, onboarding — opened by
/// an `LSUIElement` agent that is usually not the active app when asked to.
extension NSWindow {
    /// A titled window built once and kept: closing it hides it, and the next `show`
    /// brings the same one back, so its state survives.
    static func agentWindow(
        title: String,
        size: CGSize,
        styleMask: NSWindow.StyleMask,
        delegate: NSWindowDelegate?
    ) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: styleMask, backing: .buffered, defer: false)
        window.title = title
        window.delegate = delegate
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    /// Bring the window forward from an agent, in the three steps that work and in this
    /// order. `orderFrontRegardless`, because an inactive app's `orderFront` is ignored
    /// and an agent is rarely the active app when a window is asked for. Then activate —
    /// a window the user asked for is the one time the agent should come forward. Then
    /// claim key **explicitly**: ordering a window front does not make it key, and
    /// leaving that to be inferred from activation leaves the first keystroke to chance.
    /// The action palette uses it too: a panel, but one that must answer the keyboard.
    func presentFromAgent() {
        orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        makeKey()
    }
}
