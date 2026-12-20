import AppKit
import TabPanesCore

/// Translates the system's sleep, screen-off and lock notifications into two
/// signals, and remembers the last one for Diagnostics. It makes no decisions —
/// `TabController` owns what pausing means.
///
/// **All four pairs are needed**, which is not obvious and is why they are all
/// here. Closing the lid with external displays attached does not reliably post
/// `willSleep` (the machine does not sleep — only the built-in display goes),
/// and locking the screen without sleeping still drops DisplayPort monitors on
/// some docks. Fast user switching drops them too, and posts neither of the
/// other three.
final class SleepWakeMonitor {
    /// Something happened that means the displays are going away or are already
    /// gone. The string is the reason, for the log and the status menu.
    var onSuspend: ((String) -> Void)?
    /// The counterpart. It is explicitly *not* "resume now" — the display set
    /// still has to go quiet first — only "it is worth checking again".
    var onWakeSignal: ((String) -> Void)?

    private(set) var lastEvent = "none since launch"
    private(set) var isAsleep = false
    private(set) var screensAreOff = false
    private(set) var isLocked = false
    private(set) var isSessionActive = true

    private var isObserving = false

    func start() {
        guard !isObserving else { return }
        isObserving = true
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionDidResignActive), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionDidBecomeActive), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        // Locking without sleeping posts nothing on the workspace centre; these
        // two are the only notice of it, and they are distributed rather than
        // per-app.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenLocked), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenUnlocked), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    func stop() {
        guard isObserving else { return }
        isObserving = false
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    isolated deinit { stop() }

    /// Whether anything the system has told us about still rules out touching the
    /// desktop. Read by the readiness check rather than acted on here.
    var isBlocked: Bool { isAsleep || screensAreOff || isLocked || !isSessionActive }

    // MARK: - Notifications

    @objc private func willSleep() { note("will sleep", suspendFor: "asleep") { self.isAsleep = true } }

    @objc private func didWake() { note("did wake", wakeSignal: "wake") { self.isAsleep = false } }

    @objc private func screensDidSleep() { note("screens off", suspendFor: "screens off") { self.screensAreOff = true } }

    @objc private func screensDidWake() { note("screens on", wakeSignal: "screens on") { self.screensAreOff = false } }

    @objc private func sessionDidResignActive() {
        note("session switched away", suspendFor: "another login session") { self.isSessionActive = false }
    }

    @objc private func sessionDidBecomeActive() {
        note("session active", wakeSignal: "session switch") { self.isSessionActive = true }
    }

    @objc private func screenLocked() { note("screen locked", suspendFor: "locked") { self.isLocked = true } }

    @objc private func screenUnlocked() { note("screen unlocked", wakeSignal: "unlock") { self.isLocked = false } }

    private func note(
        _ event: String,
        suspendFor reason: String? = nil,
        wakeSignal: String? = nil,
        apply: () -> Void
    ) {
        apply()
        lastEvent = event
        appLog(Log.platform, "platform", "system event: \(event)")
        // Distributed notifications are not promised on the main thread, and both
        // callbacks reach the controller's timers and panels.
        if let reason {
            DispatchQueue.main.async { [weak self] in self?.onSuspend?(reason) }
        }
        if let wakeSignal {
            DispatchQueue.main.async { [weak self] in self?.onWakeSignal?(wakeSignal) }
        }
    }
}
