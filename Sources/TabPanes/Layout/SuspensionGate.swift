import CoreGraphics
import Foundation
import TabPanesCore
import TabPanesPlatform

/// Whether the desktop may be touched at all — the pause across sleep, lock and a
/// change of display set — and when it may be again.
///
/// The displays come back one at a time over several seconds and macOS moves windows
/// between them the whole while, so the app stops entirely until the display set is
/// quiet **and** the system is ready: awake, unlocked, screens on, spaces enumerable.
/// Readiness — not a timeout — ends the pause; there is deliberately no force-resume,
/// so a dock that never comes back cannot scramble anything. The user's **Restore
/// layout now** is the only other way out.
///
/// This owns *when*. *What* pausing and resuming do to the model — hiding the
/// furniture, re-homing every window — is `TabController`'s, through `onSuspend` and
/// `onResume`.
final class SuspensionGate {
    /// How long the display set must be unchanged before it counts as settled.
    static let displaySettleInterval: TimeInterval = 3.0
    /// How often to re-test readiness once the settle timer has found it wanting.
    static let readinessPollInterval: TimeInterval = 1.0
    /// How long to wait before offering the user a way out by hand.
    static let restorePromptDelay: TimeInterval = 30.0
    /// How long after a resume macOS is still expected to be moving windows about.
    ///
    /// Measured, not guessed: on a replug, the display set went quiet and the app
    /// resumed 3.5 s later with every window still where it had been — and macOS then
    /// moved one to the reconnected display *afterwards*. The window inventory was
    /// still churning 20 s after the resume. Waiting that long before laying anything
    /// out would be far worse than following the late moves, so the app resumes
    /// promptly and treats this window as "macOS is still restoring".
    static let restoreGracePeriod: TimeInterval = 15.0

    private struct Suspension {
        /// Why we paused, in the words the status menu uses.
        let reason: String
        let since: Date
        /// Reset by every display change, which is what `displaySettleInterval` is
        /// measured from.
        var lastDisplayChange: Date
        var promptShown: Bool
    }

    private let sleepWake: SleepWakeMonitor
    private let displays: DisplayRegistry
    private let spaces: SpaceRegistry

    private var suspension: Suspension?
    private let settle = Debouncer()
    /// Which readiness condition is currently keeping us paused, for the menu and
    /// Diagnostics.
    private(set) var blocker: String?
    /// One-shot guard so a paused refresh is logged once rather than on every
    /// safety-net tick.
    private var hasReportedIgnoredRefresh = false
    /// Until when a window moving is macOS restoring it rather than the user.
    private var graceUntil = Date.distantPast

    /// A pause began (not one extended). The controller hides and cancels.
    var onSuspend: (() -> Void)?
    /// The pause ended, by readiness or by hand; the reason is for the log.
    var onResume: ((String) -> Void)?
    /// The prompt appeared, or its text should be refreshed.
    var onChanged: (() -> Void)?

    init(sleepWake: SleepWakeMonitor, displays: DisplayRegistry, spaces: SpaceRegistry) {
        self.sleepWake = sleepWake
        self.displays = displays
        self.spaces = spaces
    }

    var isSuspended: Bool { suspension != nil }

    /// What the status item and its menu say while paused. Nil when running.
    var summary: String? {
        guard let suspension else { return nil }
        let elapsed = Int(Date().timeIntervalSince(suspension.since).rounded())
        let waitingFor = blocker ?? "the displays to settle"
        return "Paused (\(suspension.reason)) — waiting for \(waitingFor), \(elapsed)s"
    }

    /// Whether the floating prompt should be on screen: only after
    /// `restorePromptDelay`, because auto-resume covers every ordinary wake.
    var shouldShowPrompt: Bool { suspension?.promptShown == true }

    /// Whether macOS is still expected to be moving windows about after a resume.
    var isInGracePeriod: Bool { Date() < graceUntil }

    var graceRemaining: TimeInterval? {
        let remaining = graceUntil.timeIntervalSinceNow
        return remaining > 0 ? remaining : nil
    }

    /// True while paused, logging the first refresh it swallows — once, so the 2 s
    /// safety net does not fill the log.
    func ignores(refresh reason: String) -> Bool {
        guard let suspension else { return false }
        if !hasReportedIgnoredRefresh {
            hasReportedIgnoredRefresh = true
            appLog(Log.layout, "layout", "paused (\(suspension.reason)) — ignoring refresh (\(reason)) and any that follow")
        }
        return true
    }

    /// Stop touching the desktop until the display set is quiet and the system ready.
    /// Already paused, a further event only extends the wait: the original reason is
    /// kept, because it is the truer account of why we stopped — what we are waiting
    /// *for* is `blocker`'s job.
    func suspend(reason: String) {
        if suspension != nil {
            suspension?.lastDisplayChange = Date()
            scheduleCheck()
            return
        }
        suspension = Suspension(reason: reason, since: Date(), lastDisplayChange: Date(), promptShown: false)
        hasReportedIgnoredRefresh = false
        appLog(Log.platform, "platform", "suspend (\(reason)) — no window will be touched until the displays settle")
        onSuspend?()
        scheduleCheck()
        onChanged?()
    }

    /// The user's override, from the status menu or the restore prompt: resume
    /// whether or not the readiness checks are met.
    func restoreNow() {
        guard let suspension else { return }
        appLog(Log.platform, "platform", "manual restore while paused (\(suspension.reason), waiting for \(blocker ?? "nothing"))")
        resume(reason: "\(suspension.reason), restored by hand")
    }

    func stop() {
        settle.cancel()
    }

    /// A wake signal: test readiness after a settle interval rather than waiting on a
    /// poll already scheduled further out. Nothing when not paused.
    func recheck() { scheduleCheck() }

    /// One restartable shot: every display change resets it, so a burst of them
    /// costs one check at the end rather than one apiece.
    private func scheduleCheck(after interval: TimeInterval = SuspensionGate.displaySettleInterval) {
        guard suspension != nil else { return }
        // Nothing here is time-critical and the poll can run for as long as a screen
        // stays locked, so let the OS coalesce it — the same reason
        // `WindowRegistry`'s safety net does.
        settle.schedule(after: interval, tolerance: 0.5) { [weak self] in
            self?.attemptResume()
        }
    }

    private func attemptResume() {
        guard let suspension else { return }
        if let blocker = readinessCheck(suspension) {
            self.blocker = blocker
            // Deliberately no hard timeout that resumes anyway: readiness is the
            // gate, so a dock that never comes back cannot cause a scramble on its
            // own. The prompt is the user's override instead.
            if !suspension.promptShown, Date().timeIntervalSince(suspension.since) >= Self.restorePromptDelay {
                self.suspension?.promptShown = true
                appLog(Log.platform, "platform", "still paused after \(Int(Self.restorePromptDelay))s (waiting for \(blocker)) — offering a manual restore")
                onChanged?()
            } else if suspension.promptShown {
                // Already up: keep its elapsed count and its reason honest rather
                // than frozen at the moment it appeared.
                onChanged?()
            }
            scheduleCheck(after: Self.readinessPollInterval)
            return
        }
        resume(reason: suspension.reason)
    }

    /// Why the desktop is not ready to be touched yet, or nil when it is. Phrased
    /// for the status menu, which reads "waiting for …".
    private func readinessCheck(_ suspension: Suspension) -> String? {
        guard AXBridge.isTrusted else { return "Accessibility permission" }
        if sleepWake.isAsleep { return "the machine to wake" }
        if sleepWake.isLocked { return "the screen to be unlocked" }
        if !sleepWake.isSessionActive { return "this login session to come back" }
        if sleepWake.screensAreOff { return "the screens to come back on" }
        // Public CoreGraphics — no private symbol, no permission. A display that
        // still reports itself asleep has not finished coming back, whatever the
        // notifications have said.
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return "the display to wake" }

        displays.refresh()
        guard !displays.displays.isEmpty else { return "a display" }
        let quiet = Date().timeIntervalSince(suspension.lastDisplayChange)
        if quiet < Self.displaySettleInterval {
            return String(format: "the displays to settle (%.1fs)", Self.displaySettleInterval - quiet)
        }

        // Waking part-way through SkyLight's own recovery reports no current space,
        // which keys every layout on `SpaceRegistry.degradedSpaceUUID` and writes a
        // bogus config entry that outlives the wake. A genuinely degraded system
        // must still resume, though, or it would never run at all.
        spaces.refresh()
        if !spaces.isDegraded {
            for display in displays.displays where spaces.currentSpace(onDisplay: display) == nil {
                return "space enumeration on \(display.name)"
            }
        }
        return nil
    }

    private func resume(reason: String) {
        settle.cancel()
        let paused = suspension.map { Date().timeIntervalSince($0.since) } ?? 0
        suspension = nil
        blocker = nil
        hasReportedIgnoredRefresh = false
        appLog(Log.platform, "platform", String(format: "resuming after %@ (%.1fs paused)", reason, paused))
        // macOS is not finished yet, whatever the display notifications say.
        graceUntil = Date().addingTimeInterval(Self.restoreGracePeriod)
        onResume?(reason)
    }
}
