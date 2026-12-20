import AppKit
import TabPanesCore
import TabPanesPlatform

/// Space switching, via macOS's own "Switch to Desktop N" shortcut.
///
/// **`CGSManagedDisplaySetCurrentSpace` was the primary path and has been
/// removed. It does not switch spaces on macOS 26 — it corrupts state.** Measured
/// on a three-display setup (macOS 26, Darwin 25.5), 5 attempts across every call
/// ordering including the `CGSShowSpaces` + `CGSHideSpaces` + set incantation:
/// the CGS "Current Space" field takes the new value every time, and the window
/// server keeps compositing the old space. The on-screen window list — which is
/// per-space, and is this app's ground truth for which space is showing — did not
/// follow in 4 of 5 attempts, and the one that did coincided with an unrelated
/// window appearing.
///
/// Two consequences made this the worst possible failure mode:
///
/// 1. The user is left **desynced**: the screen shows one space, CGS believes
///    another, and macOS's *own* switching then refuses to move because it thinks
///    it is already there. Recovery needs Mission Control or a trackpad swipe.
/// 2. Verification was self-confirming. `verify` compared the CGS current-space
///    UUID against the value we had just written into that same field, so it
///    always passed — the app logged "switched to space 2 in 215 ms", believed
///    itself healthy, and therefore never tried the strategy that works.
///
/// So the synthetic keystroke is not a fallback any more, it is the only path: it
/// asks the window server to perform a real transition, which is the thing CGS
/// bookkeeping cannot be made to do from a normal user process with SIP on.
/// Enumeration (`CGSCopyManagedDisplaySpaces`) is unaffected and still used.
///
/// The cost is the animation the fast path existed to avoid: macOS's own transition,
/// measured at ~340 ms, which we absorb rather than ask the user to turn off.
///
/// Held keys coalesce to a *target* index rather than queueing steps — stepping
/// through intermediate spaces is exactly what makes the built-in shortcut slow.
final class SpaceSwitcher {
    enum Strategy: String, CustomStringConvertible {
        case desktopKeystroke = "synthetic “Switch to Desktop N” keystroke"
        case relativeKeystroke = "synthetic “Move left/right a space” keystroke, stepped"
        case unavailable = "no strategy available"

        var description: String { rawValue }
    }

    enum Health: String, CustomStringConvertible {
        case untested, healthy, unhealthy
        var description: String { rawValue }
    }

    /// Whether the last switch was observed to actually land. Trustworthy in a way
    /// the old check was not: after a keystroke, the current-space field is updated
    /// by the window server having genuinely moved, not by us.
    private(set) var primaryHealth: Health = .untested
    private(set) var lastStrategy: Strategy = .unavailable
    private(set) var lastSwitchDuration: TimeInterval?

    var onSwitchCompleted: (() -> Void)?

    private let displays: DisplayRegistry
    private let spaces: SpaceRegistry

    /// Coalescing window. Long enough to absorb key auto-repeat, short enough to
    /// feel instant.
    private let coalesceInterval: TimeInterval = 0.025
    /// Gap between stepped relative moves. Each one is a real animated transition,
    /// so they cannot be posted back-to-back without losing some.
    private let relativeStepInterval: TimeInterval = 0.45
    /// How often to look for the switch having landed, and for how long. The
    /// transition is a full animated slide, measured at ~340 ms from chord to
    /// observed; the timeout is the one the desktop mover holds a window for.
    private let landingPoll: TimeInterval = 0.05
    private let landingTimeout: TimeInterval = 2.0
    private var pendingTarget: (displayUUID: String, index: Int)?
    private let coalesce = Debouncer()

    init(displays: DisplayRegistry, spaces: SpaceRegistry) {
        self.displays = displays
        self.spaces = spaces
    }

    /// Either mechanism is enough: a direct chord jumps straight to a desktop, and
    /// the relative one can walk to any of them.
    var isAvailable: Bool {
        !Self.enabledDesktopShortcuts().isEmpty
            || Self.relativeShortcut(forward: true) != nil
            || Self.relativeShortcut(forward: false) != nil
    }

    // MARK: - Public actions

    func switchToUserSpace(index: Int, on display: DisplayInfo? = nil) {
        guard let display = display ?? spaces.activeDisplay else { return }
        enqueue(displayUUID: display.uuid, index: index)
    }

    /// Switch now, bypassing the coalescer, and report whether it landed — for a caller
    /// with more to do once it has, like carrying a dragged tab's window back from its
    /// own desktop. A pending coalesced switch is dropped: this one supersedes it.
    func switchAndWait(toUserSpace index: Int, on display: DisplayInfo) async -> Bool {
        pendingTarget = nil
        coalesce.cancel()
        return await perform(index: index, on: display)
    }

    func switchRelative(_ delta: Int, on display: DisplayInfo? = nil) {
        guard let display = display ?? spaces.activeDisplay else { return }
        spaces.refresh()
        let count = spaces.userSpaceCount(onDisplay: display)
        // Accumulate against the pending target, not the current space, so
        // holding the key lands one jump away instead of N.
        let base = pendingTarget?.displayUUID == display.uuid
            ? pendingTarget!.index
            : (spaces.currentUserSpaceIndex(onDisplay: display) ?? 1)
        guard count > 0 else {
            // Without enumeration there is no index to aim at, and the OS's own
            // *relative* shortcut cannot be posted blind: its chord is
            // user-configurable, and on the machine this was diagnosed on
            // "Move left/right a space" had been remapped from ⌃←/⌃→ to ⌃⇧←/⌃⇧→
            // — so the hard-coded ⌃←/⌃→ this used to post was disabled and did
            // nothing at all, silently. Read the real chord rather than guess.
            postRelativeKeystroke(delta)
            return
        }
        // Clamp rather than wrap: wrapping past the last desktop is disorienting
        // and the OS does not do it either. The out-of-range step is detected
        // *before* clamping, because clamping alone would enqueue the desktop we
        // are already on and `perform` would return early in silence — which reads
        // as a dropped keystroke rather than as the end of the list.
        let target = base + delta
        guard target >= 1, target <= count else {
            EdgeFeedback.beep()
            return
        }
        enqueue(displayUUID: display.uuid, index: target)
    }

    private func enqueue(displayUUID: String, index: Int) {
        pendingTarget = (displayUUID, index)
        coalesce.schedule(after: coalesceInterval) { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        guard let target = pendingTarget else { return }
        pendingTarget = nil
        guard let display = displays.display(uuid: target.displayUUID) else { return }
        Task { await perform(index: target.index, on: display) }
    }

    // MARK: - Strategies

    @discardableResult
    private func perform(index: Int, on display: DisplayInfo) async -> Bool {
        let start = Date()
        spaces.refresh()

        let current = spaces.currentUserSpaceIndex(onDisplay: display)
        if current == index {
            return true // already there
        }
        let expected = spaces.userSpace(atIndex: index, onDisplay: display)?.uuid

        // Prefer the direct chord: one keystroke, one transition, whatever the
        // distance. It only exists for desktops the user has bound a number to.
        if let chord = Self.desktopShortcut(index) {
            lastStrategy = .desktopKeystroke
            SyntheticInput.postKeystroke(keyCode: CGKeyCode(chord.keyCode), flags: chord.flags)
            return await verify(expected: expected, on: display, index: index, startedAt: start)
        }

        // No number bound to this desktop — walk to it with the relative shortcut,
        // which has no such limit. This is what makes desktop 5, 9 or 12 reachable
        // without the user having to bind a shortcut per desktop.
        guard let current else {
            appLog(Log.spaces, "spaces", "cannot switch to desktop \(index): no direct shortcut, and the current desktop is unknown so there is nothing to step from")
            lastStrategy = .unavailable
            return false
        }
        return await stepRelatively(to: index, from: current, on: display, expected: expected, startedAt: start)
    }

    /// Post the OS's "Move left/right a space" chord once per desktop of distance.
    ///
    /// Each step is a real animated transition, and posting them back-to-back drops
    /// some, so they are spaced by `relativeStepInterval`.
    private func stepRelatively(
        to index: Int,
        from current: Int,
        on display: DisplayInfo,
        expected: String?,
        startedAt start: Date
    ) async -> Bool {
        let forward = index > current
        guard let chord = Self.relativeShortcut(forward: forward) else {
            let enabled = Self.enabledDesktopShortcuts().sorted()
            appLog(Log.spaces, "spaces", "cannot reach desktop \(index): neither “Switch to Desktop \(index)” nor “Move \(forward ? "right" : "left") a space” is enabled in System Settings → Keyboard → Keyboard Shortcuts → Mission Control (direct shortcuts: \(enabled.isEmpty ? "none" : enabled.map(String.init).joined(separator: ", ")))")
            lastStrategy = .unavailable
            EdgeFeedback.beep()
            return false
        }
        let steps = min(abs(index - current), Self.maximumDesktopIndex)
        lastStrategy = .relativeKeystroke
        for step in 0..<steps {
            if step > 0 { await pause(relativeStepInterval) }
            SyntheticInput.postKeystroke(keyCode: CGKeyCode(chord.keyCode), flags: chord.flags)
        }
        return await verify(expected: expected, on: display, index: index, startedAt: start)
    }

    /// Watch for the switch to land, and say so if it never does.
    ///
    /// This check is only meaningful because we no longer write the field we are
    /// reading. The old version compared the CGS current-space UUID against the
    /// value it had just written there itself, so it passed unconditionally and
    /// hid a switch that never visually happened.
    ///
    /// It **polls until the desktop is seen to change**, like the desktop mover's hold.
    /// It used to look once, 0.35 s after the chord — against a transition measured at
    /// ~340 ms, so a switch that landed a few milliseconds late was reported as
    /// "did not land" and marked the strategy unhealthy (seen in the 2026-12-05 log:
    /// the space-change notification arrived straight after the failure line).
    private func verify(expected spaceUUID: String?, on display: DisplayInfo, index: Int, startedAt start: Date) async -> Bool {
        let deadline = Date().addingTimeInterval(landingTimeout)
        var landed = false
        while !landed, Date() < deadline {
            await pause(landingPoll)
            spaces.refresh()
            landed = spaces.currentUserSpaceIndex(onDisplay: display) == index
        }
        lastSwitchDuration = Date().timeIntervalSince(start)
        if landed {
            primaryHealth = .healthy
            appLog(Log.spaces, "spaces", "switched to desktop \(index) in \(Int((lastSwitchDuration ?? 0) * 1000))ms via \(lastStrategy)")
        } else {
            primaryHealth = .unhealthy
            let actual = spaces.currentUserSpaceIndex(onDisplay: display)
            appLog(Log.spaces, "spaces", "switch to desktop \(index) did not land within \(landingTimeout)s (wanted \(spaceUUID?.prefix(8) ?? "?")…, on desktop \(actual.map(String.init) ?? "unknown")) — check that its Mission Control shortcut is enabled")
        }
        // Focus reconciliation deliberately waits for verification. Doing it
        // immediately reads a window list that still describes the space we
        // just left, and activating an app from *there* makes macOS switch
        // straight back — an endless bounce.
        if landed { reconcileFocus(on: display) }
        onSwitchCompleted?()
        return landed
    }

    /// A wait between steps. Nothing cancels a switch once its chord is posted.
    private func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// Last resort when enumeration is unavailable, so there is no index to aim
    /// at: the OS's own *relative* move, at whatever chord it is actually bound to.
    private func postRelativeKeystroke(_ delta: Int) {
        guard let chord = Self.relativeShortcut(forward: delta > 0) else {
            appLog(Log.spaces, "spaces", "cannot switch relatively: “Move \(delta > 0 ? "right" : "left") a space” is not enabled in System Settings → Keyboard → Keyboard Shortcuts → Mission Control")
            lastStrategy = .unavailable
            return
        }
        lastStrategy = .relativeKeystroke
        SyntheticInput.postKeystroke(keyCode: CGKeyCode(chord.keyCode), flags: chord.flags)
        Task { [weak self] in
            // No index to watch for here — that is why this path exists — so the
            // transition's measured length is all there is to wait on.
            try? await Task.sleep(for: .seconds(0.35))
            self?.spaces.refresh()
            self?.onSwitchCompleted?()
        }
    }

    /// Give focus to something on the space we just switched to, so the Dock and
    /// menu bar do not lag behind.
    ///
    /// Only called once the switch is *verified*, and it does as little as it can
    /// get away with. Activating an app is the one action here that can move the
    /// user between spaces on its own, so it happens only when nothing on the
    /// target space already holds focus.
    private func reconcileFocus(on display: DisplayInfo) {
        // The on-screen list only contains windows on the current space, so this is
        // also the check that the list has caught up.
        // Never our own: the headers and dividers are normal-level windows, and one of
        // them being "in front" must not get our agent activated.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let candidates = OnScreenWindows.normal().filter { $0.pid != ownPID && display.frame.intersects($0.bounds) }
        guard let front = candidates.first else { return }

        if let frontmost = NSWorkspace.shared.frontmostApplication,
           candidates.contains(where: { $0.pid == frontmost.processIdentifier }) {
            // Something here already has focus. Leave it alone — re-activating
            // risks pulling the user to whichever space that app considers active.
            return
        }
        NSRunningApplication(processIdentifier: front.pid)?.activate()
    }

    // MARK: - The OS's own Mission Control shortcuts

    /// A chord as macOS has it configured.
    struct Chord {
        let keyCode: UInt32
        let flags: CGEventFlags

        /// Whether one of our bindings is the very same chord.
        ///
        /// Needed because our default desktop shortcut `⌃←/→` is also macOS's
        /// factory chord for "Move left/right a space" — see
        /// `AppDelegate.bindingsToRegister` for what is done about that.
        func matches(_ binding: HotkeyBinding) -> Bool {
            guard let keyCode = binding.keyCode, keyCode == self.keyCode else { return false }
            return CarbonModifiers(flags) == binding.modifiers
        }
    }

    static let maximumDesktopIndex = SymbolicHotkeys.maximumDesktopIndex

    private static func symbolicHotkeys() -> [String: Any] {
        UserDefaults(suiteName: "com.apple.symbolichotkeys")?
            .dictionary(forKey: "AppleSymbolicHotKeys") ?? [:]
    }

    /// The configured chord for one symbolic hotkey, or nil when it is unavailable —
    /// parsed by `SymbolicHotkeys`, where the rules and their tests live.
    private static func chord(forHotkeyID id: Int) -> Chord? {
        SymbolicHotkeys.chord(id: id, in: symbolicHotkeys())
            .map { Chord(keyCode: $0.keyCode, flags: $0.modifiers.cgEventFlags) }
    }

    static func desktopShortcut(_ index: Int) -> Chord? {
        SymbolicHotkeys.desktopID(index).flatMap { chord(forHotkeyID: $0) }
    }

    static func relativeShortcut(forward: Bool) -> Chord? {
        SymbolicHotkeys.relativeIDs(forward: forward).lazy.compactMap { chord(forHotkeyID: $0) }.first
    }

    /// Which desktops have a direct shortcut. Not the same as which are reachable —
    /// `Move left/right a space` reaches any of them, one step at a time, and is
    /// what covers a desktop the user never bound a number to.
    static func enabledDesktopShortcuts() -> Set<Int> {
        Set((1...maximumDesktopIndex).filter { desktopShortcut($0) != nil })
    }

    /// Kept for onboarding, which asks the yes/no question.
    static func directSpaceShortcutsEnabled() -> Bool {
        !enabledDesktopShortcuts().isEmpty
    }

    var diagnosticsSummary: String {
        let enabled = Self.enabledDesktopShortcuts().sorted()
        let relative = [(false, "left"), (true, "right")].map { forward, label in
            Self.relativeShortcut(forward: forward).map { "\(label) \(Self.describe($0))" } ?? "\(label) DISABLED"
        }.joined(separator: ", ")
        var lines = [
            "space switching",
            "  strategy           macOS's own Mission Control shortcuts",
            "  direct jumps       \(enabled.isEmpty ? "none enabled" : enabled.map { "\($0)=\(Self.desktopShortcut($0).map(Self.describe) ?? "?")" }.joined(separator: "  "))",
            "  step one at a time \(relative)",
        ]
        // A desktop with no number of its own is still reachable by stepping, so
        // spell out what is actually unreachable rather than implying a cap.
        if !isAvailable {
            lines.append("  ⚠ NO shortcut enabled at all — switching cannot work, see onboarding")
        } else if enabled.isEmpty {
            lines.append("  note               no direct jumps; every switch steps one desktop at a time")
        }
        lines.append("  last switch        \(primaryHealth == .unhealthy ? "DID NOT LAND" : String(describing: primaryHealth))")
        lines.append("  last strategy      \(lastStrategy)")
        lines.append("  last duration      \(lastSwitchDuration.map { "\(Int($0 * 1000))ms" } ?? "—")")
        lines.append("  CGS direct switch  removed: it updates CGS state without moving the")
        lines.append("                     window server, which desyncs the display and breaks")
        lines.append("                     macOS's own switching. Enumeration still uses SkyLight.")
        return lines.joined(separator: "\n")
    }

    static func describe(_ chord: Chord) -> String {
        CarbonModifiers(chord.flags).symbols + KeyCode.label(for: chord.keyCode)
    }
}
