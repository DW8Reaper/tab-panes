import AppKit
import ApplicationServices
import TabPanesCore
import TabPanesPlatform

/// How to ask a window to take a frame.
///
/// There is no single sequence every app honours, which Phase 0 demonstrated:
/// IntelliJ takes the obvious one, Terminal quantises whatever it is given, and
/// Firefox would not accept a column-sized height at all. So the strategies are
/// enumerated, tried in order, and the one that works for an app is remembered.
enum FrameStrategy: String, CaseIterable, CustomStringConvertible {
    /// Size before position: an app that clamps to a minimum size would otherwise
    /// end up positioned for a size it refused.
    case sizeThenPosition
    /// The reverse. Some apps validate a resize against the display the window is
    /// currently on, so moving first changes what they will accept.
    case positionThenSize
    /// Size, position, size again — for apps still mid-layout when the first
    /// request lands.
    case sizeTwice
    /// Clear the macOS "maximized" flag first: a zoomed window commonly refuses to
    /// resize until it is unzoomed.
    case unzoomThenPositionSize
    /// One attribute per verification pass, never both at once.
    ///
    /// Firefox accepts a resize and accepts a move, but applies whichever write
    /// arrives second against state from *before* the first landed, so one of them
    /// is always lost. Separating the two writes in time is the only sequence that
    /// can work, and it cannot be done by blocking — the pass timer provides the
    /// gap.
    case staged

    var description: String {
        self == .staged ? "staged (one attribute per pass)" : rawValue
    }
}

/// The only thing in the app that mutates other applications' windows.
///
/// Two operations, deliberately kept apart:
///   * `apply(_:)` sets frames — happens when a layout changes, not when a tab
///     is clicked.
///   * `raise(_:)` changes z-order only — this is what a tab switch does, and it
///     touches no geometry at all. That separation is the entire reason this
///     design avoids the offscreen-render bugs of move-based tabbing.
final class Placement {
    /// Log every intended mutation and apply none. Wired to `--dry-run` and the
    /// menu-bar toggle so the whole pipeline can be exercised safely. Read live from
    /// the configuration — it used to be a copy, re-synced by hand at two sites.
    var dryRun: Bool { isDryRun() }
    private let isDryRun: () -> Bool

    /// Frames within this tolerance are considered already correct, so we don't
    /// pester apps that round or clamp their sizes.
    private let tolerance: CGFloat = 2

    private let registry: WindowRegistry
    private(set) var lastAppliedFrames: [WindowID: CGRect] = [:]
    /// Windows that would not take the frame they were given, surfaced in
    /// diagnostics as the per-app quirk list.
    private(set) var stubbornWindows: Set<WindowID> = []

    /// Windows that settled somewhere other than their target — centred, or
    /// quantised like Terminal. With `stubbornWindows`, what diagnostics lists as
    /// "not filling their column": centring takes a window out of the stubborn set,
    /// so the report would otherwise forget it the moment we stopped trying.
    var unfilledWindows: Set<WindowID> {
        stubbornWindows.union(settledFrames.compactMap { windowID, settled in
            settled.achieved.isApproximatelyEqual(to: settled.target, tolerance: tolerance) ? nil : windowID
        })
    }

    /// Windows the user has resized by hand inside their column.
    ///
    /// A marked window is skipped by `setFrame`, so the size the user chose
    /// survives the next unrelated refresh instead of being snapped back to the
    /// column frame. This is a deliberate, user-initiated exception to "every
    /// window in a column gets the identical frame": a window made *larger* than
    /// its column is no longer fully occluded by its column-mates and will peek
    /// out from behind the active tab. Refit is the repair, which is why the
    /// column header offers it whenever this set is non-empty for that column.
    ///
    /// Session-only, deliberately: a hand resize is a temporary "let me see this
    /// one thing", not a layout decision worth persisting.
    private(set) var manuallySized: Set<WindowID> = []

    /// Pane members we leave exactly where they are (`TabController.isTabEligible`), set
    /// by the controller. Either a floating tab, whose window is the user's to place, or a
    /// member holding its tab while a dialog flips its attributes: a window that reads as
    /// non-resizable because of someone else's dialog would refuse the frame, and the
    /// ladder would then learn a strategy for the whole app from it.
    var unframed: Set<WindowID> = []

    /// The best a window would do for a given target.
    ///
    /// Without this, an app that legitimately cannot honour the exact rect —
    /// Terminal quantises to whole character cells — never satisfies the equality
    /// check, so every refresh would ask it to resize again, forever. Remembering
    /// where it settled turns that into a no-op.
    private var settledFrames: [WindowID: (target: CGRect, achieved: CGRect)] = [:]

    /// Strategy known to work for an app, keyed by bundle id. Learned at runtime,
    /// so a quirky app costs extra AX round-trips once rather than every layout.
    private(set) var learnedStrategies: [String: FrameStrategy] = [:]

    /// Strategies already tried for a window's current target, so the ladder is
    /// climbed once and not repeated.
    private var attempts: [WindowID: (target: CGRect, tried: Set<FrameStrategy>)] = [:]

    /// Progress through the staged strategy, which needs several passes.
    private var stagedPasses: [WindowID: Int] = [:]
    /// Enough to set size, then position, then correct each once. Beyond this the
    /// app is fighting us and centring is the better answer.
    private let maximumStagedPasses = 4

    /// Whether anything is still waiting on a verification pass.
    var hasPendingWork: Bool { !stubbornWindows.isEmpty }

    init(registry: WindowRegistry, isDryRun: @escaping () -> Bool) {
        self.registry = registry
        self.isDryRun = isDryRun
    }

    // MARK: - Framing

    /// Frame every window in the layout. Windows already at their target are
    /// skipped entirely.
    func apply(_ result: LayoutResult) {
        for (windowID, frame) in result.placements {
            setFrame(of: windowID, to: frame)
        }
    }

    // MARK: - Hand-resized windows

    /// - Returns: true if this is news, so the caller can refresh the header that
    ///   now needs a refit button.
    @discardableResult
    func markManuallySized(_ windowID: WindowID) -> Bool {
        // It is no longer stubborn, it is where the user wants it. Leaving it in
        // that set would keep the verification passes poking at it forever.
        stubbornWindows.remove(windowID)
        return manuallySized.insert(windowID).inserted
    }

    func clearManualSize(_ windowID: WindowID) { manuallySized.remove(windowID) }
    func isManuallySized(_ windowID: WindowID) -> Bool { manuallySized.contains(windowID) }

    /// Is this frame simply where we last put the window ourselves?
    ///
    /// Apps emit move and resize notifications after our own writes have been
    /// un-suppressed — Terminal settles on its own character-cell grid, Firefox
    /// lands a staged write late. Neither is the user reaching for the resize
    /// corner, and treating them as one would leave a refit button showing on a
    /// column nobody touched.
    func matchesLastApplied(_ windowID: WindowID, frame: CGRect) -> Bool {
        guard let last = lastAppliedFrames[windowID] else { return false }
        return last.isApproximatelyEqual(to: frame, tolerance: tolerance)
    }

    @discardableResult
    func setFrame(of windowID: WindowID, to target: CGRect) -> Bool {
        // The user sized this one by hand. Leave it exactly as they left it —
        // re-applying the column frame here is what used to snap a manual resize
        // back on the next refresh that had nothing to do with it.
        if manuallySized.contains(windowID) { return false }
        if unframed.contains(windowID) { return false }
        guard let tracked = registry.windows[windowID] else { return false }
        let current = AXBridge.frame(of: tracked.element) ?? tracked.snapshot.frame

        if current.isApproximatelyEqual(to: target, tolerance: tolerance) {
            recordSuccess(windowID: windowID, target: target, achieved: current)
            return true
        }
        // Already sitting where this app last settled for this same target: asking
        // again would achieve nothing and would resize it on every refresh.
        if let settled = settledFrames[windowID],
           settled.target.isApproximatelyEqual(to: target, tolerance: 1),
           current.isApproximatelyEqual(to: settled.achieved, tolerance: tolerance) {
            registry.updateFrame(of: windowID, to: current)
            return false
        }
        guard !dryRun else {
            appLog(Log.layout, "layout", "DRY RUN would frame \(tracked.snapshot.label) → \(target.debugLabel)")
            return true
        }
        // A staged sequence is deliberately spread over several passes. A routine
        // refresh landing in the middle of one would undo the progress by writing
        // both attributes at once, which is the very thing staging avoids.
        if stagedPasses[windowID] != nil { return false }

        let strategy = learnedStrategies[tracked.snapshot.bundleID] ?? .sizeThenPosition
        return attempt(strategy, on: tracked, windowID: windowID, target: target)
    }

    /// Try one strategy and record what came of it.
    private func attempt(
        _ strategy: FrameStrategy,
        on tracked: TrackedWindow,
        windowID: WindowID,
        target: CGRect
    ) -> Bool {
        // We are about to move this window; ignore the notifications it sends back
        // so placement and the registry don't chase each other.
        registry.suppress(pid: tracked.pid)
        perform(strategy, element: tracked.element, target: target)

        var record = attempts[windowID] ?? (target, [])
        if !record.target.isApproximatelyEqual(to: target, tolerance: 1) { record = (target, []) }
        record.tried.insert(strategy)
        attempts[windowID] = record

        let achieved = AXBridge.frame(of: tracked.element) ?? .null
        if achieved.isApproximatelyEqual(to: target, tolerance: tolerance) {
            if learnedStrategies[tracked.snapshot.bundleID] != strategy {
                learnedStrategies[tracked.snapshot.bundleID] = strategy
                appLog(Log.layout, "layout", "\(tracked.snapshot.appName) frames correctly with \(strategy)")
            }
            recordSuccess(windowID: windowID, target: target, achieved: achieved)
            return true
        }

        lastAppliedFrames[windowID] = achieved
        settledFrames[windowID] = (target, achieved)
        registry.updateFrame(of: windowID, to: achieved)
        // Not necessarily a refusal: some toolkits apply AX frame changes
        // asynchronously, so this read can be too early. The delayed verification
        // pass decides, and climbs the strategy ladder if needed.
        if stubbornWindows.insert(windowID).inserted {
            appLog(Log.layout, "layout", "\(tracked.snapshot.label) did not take the frame with \(strategy): wanted \(target.debugLabel), read \(achieved.debugLabel)")
        }
        return false
    }

    private func perform(_ strategy: FrameStrategy, element: AXUIElement, target: CGRect) {
        let position = kAXPositionAttribute as String
        let size = kAXSizeAttribute as String
        switch strategy {
        case .sizeThenPosition:
            AXBridge.set(element, size, target.size)
            AXBridge.set(element, position, target.origin)
        case .positionThenSize:
            AXBridge.set(element, position, target.origin)
            AXBridge.set(element, size, target.size)
        case .sizeTwice:
            AXBridge.set(element, size, target.size)
            AXBridge.set(element, position, target.origin)
            AXBridge.set(element, size, target.size)
        case .unzoomThenPositionSize:
            if AXBridge.bool(element, "AXZoomed") == true {
                AXBridge.set(element, "AXZoomed", false)
            }
            AXBridge.set(element, position, target.origin)
            AXBridge.set(element, size, target.size)
        case .staged:
            // Only the first stage here; the verification passes carry it on.
            AXBridge.set(element, size, target.size)
        }
    }

    private func recordSuccess(windowID: WindowID, target: CGRect, achieved: CGRect) {
        stubbornWindows.remove(windowID)
        lastAppliedFrames[windowID] = achieved
        settledFrames[windowID] = (target, achieved)
        attempts.removeValue(forKey: windowID)
        stagedPasses.removeValue(forKey: windowID)
        registry.updateFrame(of: windowID, to: achieved)
    }

    /// Second pass, run shortly after a layout: give the windows that did not land
    /// the next strategy in the ladder, and centre the ones that never will.
    ///
    /// Deliberately off the hot path. Each window is poked at most once per
    /// strategy per target, so even a completely immovable app costs a bounded
    /// number of extra AX calls and then nothing.
    func verifyPending(_ result: LayoutResult) {
        guard !dryRun, !stubbornWindows.isEmpty else { return }
        for (windowID, target) in result.placements where stubbornWindows.contains(windowID) {
            guard !manuallySized.contains(windowID), !unframed.contains(windowID) else { continue }
            guard let tracked = registry.windows[windowID] else { continue }
            let current = AXBridge.frame(of: tracked.element) ?? .null

            // It may simply have landed late — Firefox reads back its old frame
            // immediately after a resize.
            if current.isApproximatelyEqual(to: target, tolerance: tolerance) {
                // A staged sequence completes here rather than inside attempt(),
                // so this is where that strategy gets learned.
                if stagedPasses[windowID] != nil, learnedStrategies[tracked.snapshot.bundleID] != .staged {
                    learnedStrategies[tracked.snapshot.bundleID] = .staged
                    appLog(Log.layout, "layout", "\(tracked.snapshot.appName) frames correctly with \(FrameStrategy.staged)")
                }
                recordSuccess(windowID: windowID, target: target, achieved: current)
                appLog(Log.layout, "layout", "\(tracked.snapshot.label) reached its frame")
                continue
            }

            if let next = nextStrategy(for: windowID, target: target) {
                settledFrames.removeValue(forKey: windowID)
                if next == .staged {
                    applyStagedStep(on: tracked, windowID: windowID, target: target, current: current)
                } else if attempt(next, on: tracked, windowID: windowID, target: target) {
                    appLog(Log.layout, "layout", "\(tracked.snapshot.label) settled using \(next)")
                }
                continue
            }

            // Every strategy exhausted: this app will not fill its column. Centre
            // whatever size it *will* accept, so the result looks intentional and
            // stays wholly inside the column — which keeps it fully occluded by its
            // column-mates, preserving the stacking property.
            centerInColumn(tracked: tracked, windowID: windowID, target: target, current: current)
        }
    }

    /// One attribute per pass, whichever is currently wrong.
    ///
    /// This is the only sequence available to an app that loses a write when two
    /// arrive together: the gap between passes is what lets the first one land
    /// before the second is computed. Bounded, because an app that reverts each
    /// write as fast as we make it would otherwise ping-pong forever.
    private func applyStagedStep(on tracked: TrackedWindow, windowID: WindowID, target: CGRect, current: CGRect) {
        let passes = stagedPasses[windowID] ?? 0
        guard passes < maximumStagedPasses else {
            markTried(.staged, windowID: windowID, target: target)
            appLog(Log.layout, "layout", "\(tracked.snapshot.label) will not hold both size and position — giving up after \(passes) staged passes")
            return
        }
        stagedPasses[windowID] = passes + 1
        registry.suppress(pid: tracked.pid)

        let sizeWrong = !current.hasApproximatelySameSize(as: target, tolerance: tolerance)
        if sizeWrong {
            AXBridge.set(tracked.element, kAXSizeAttribute as String, target.size)
        } else {
            AXBridge.set(tracked.element, kAXPositionAttribute as String, target.origin)
        }
        // Deliberately no read-back: the point of staging is to let this land in
        // its own time. The next pass judges it.
    }

    private func markTried(_ strategy: FrameStrategy, windowID: WindowID, target: CGRect) {
        var record = attempts[windowID] ?? (target, [])
        if !record.target.isApproximatelyEqual(to: target, tolerance: 1) { record = (target, []) }
        record.tried.insert(strategy)
        attempts[windowID] = record
    }

    private func nextStrategy(for windowID: WindowID, target: CGRect) -> FrameStrategy? {
        guard let record = attempts[windowID],
              record.target.isApproximatelyEqual(to: target, tolerance: 1) else {
            return FrameStrategy.allCases.first
        }
        return FrameStrategy.allCases.first { !record.tried.contains($0) }
    }

    /// The last rung, and it is **terminal**: the window leaves `stubbornWindows` here,
    /// whether or not the centred origin sticks. It did not use to, so a window that
    /// could not be centred kept the verification loop alive — re-centring and logging
    /// "centred instead" every 0.35 s, twelve passes after every refresh. Observed
    /// 2026-12-05 with IntelliJ held at 1040 pt tall in a 502 pt pane: centring that
    /// puts its top edge above the menu bar, macOS clamps it back, and the next pass
    /// tried again. `settledFrames` then keeps `setFrame` from re-asking for the same
    /// target; refit, or a new target, starts the ladder over.
    private func centerInColumn(tracked: TrackedWindow, windowID: WindowID, target: CGRect, current: CGRect) {
        stubbornWindows.remove(windowID)
        guard !current.isNull else { return }
        let centered = LayoutEngine.centered(size: current.size, in: target)
        guard !current.isApproximatelyEqual(to: centered, tolerance: tolerance) else {
            settledFrames[windowID] = (target, current)
            return
        }
        registry.suppress(pid: tracked.pid)
        AXBridge.set(tracked.element, kAXPositionAttribute as String, centered.origin)
        let achieved = AXBridge.frame(of: tracked.element) ?? centered
        lastAppliedFrames[windowID] = achieved
        settledFrames[windowID] = (target, achieved)
        registry.updateFrame(of: windowID, to: achieved)
        let outcome = achieved.isApproximatelyEqual(to: centered, tolerance: tolerance)
            ? "centred instead"
            : "left where it landed (centring wanted \(centered.debugLabel))"
        appLog(Log.layout, "layout", "\(tracked.snapshot.label) will not fill its column (\(achieved.debugLabel) in \(target.debugLabel)) — \(outcome)")
    }

    /// Forget a window entirely — it left its column, closed, or is being refitted.
    ///
    /// Dropping `settledFrames`, `attempts` and `stagedPasses` together restarts
    /// the strategy ladder from the top, which is exactly what refit means: ask
    /// again properly, rather than believing an earlier "this is the best it will
    /// do" that was measured against a target that no longer applies.
    func forget(_ windowID: WindowID) {
        settledFrames.removeValue(forKey: windowID)
        attempts.removeValue(forKey: windowID)
        stagedPasses.removeValue(forKey: windowID)
        stubbornWindows.remove(windowID)
        lastAppliedFrames.removeValue(forKey: windowID)
        manuallySized.remove(windowID)
    }

    /// Drop bookkeeping for windows that no longer exist, so these dictionaries
    /// cannot grow for the lifetime of the process. Learned strategies are kept:
    /// they describe an app, not a window, and stay true after a window closes.
    func forgetAll(except live: Set<WindowID>) {
        settledFrames = settledFrames.filter { live.contains($0.key) }
        attempts = attempts.filter { live.contains($0.key) }
        stagedPasses = stagedPasses.filter { live.contains($0.key) }
        lastAppliedFrames = lastAppliedFrames.filter { live.contains($0.key) }
        stubbornWindows.formIntersection(live)
        manuallySized.formIntersection(live)
    }

    // MARK: - Raising (tab switching)

    /// Bring a window to the front of its stack. **Moves nothing.**
    func raise(_ windowID: WindowID) {
        guard let tracked = registry.windows[windowID] else { return }
        guard !dryRun else {
            appLog(Log.layout, "layout", "DRY RUN would raise \(tracked.snapshot.label)")
            return
        }
        AXBridge.raise(tracked.element, pid: tracked.pid)
    }

    /// Did the window actually reach the front of the given set? Used to verify a
    /// raise took effect rather than assuming it did.
    func isFrontmost(_ windowID: WindowID, among candidates: Set<WindowID>) -> Bool {
        guard let front = registry.zOrder().first(where: { candidates.contains($0) }) else { return false }
        return front == windowID
    }

    // MARK: - Closing

    /// Close one window the way the user would, by pressing its own close button
    /// — so the app still gets to put up a save sheet, and may still refuse.
    ///
    /// **Moves nothing, and does not touch the column model.** The window is
    /// removed by the ordinary disappearance path once it is actually gone;
    /// removing it here would make a cancelled save sheet leave a tab missing.
    ///
    /// `false` means the window has no usable close button. Under dry run this
    /// returns `true`, so the caller's fallback — which quits an application —
    /// is never reached while nothing is supposed to be happening.
    func close(_ windowID: WindowID) -> Bool {
        guard let tracked = registry.windows[windowID] else { return false }
        guard !dryRun else {
            appLog(Log.layout, "layout", "DRY RUN would close \(tracked.snapshot.label)")
            return true
        }
        return AXBridge.close(tracked.element)
    }

    /// The fallback for a window with no close button. A far bigger hammer than
    /// closing one window — it takes every other window of that app with it,
    /// including ones on other spaces — so the caller confirms first.
    func quitApplication(owning windowID: WindowID) -> Bool {
        guard let tracked = registry.windows[windowID] else { return false }
        guard !dryRun else {
            appLog(Log.layout, "layout", "DRY RUN would quit \(tracked.snapshot.appName) for #\(windowID)")
            return true
        }
        guard let app = NSRunningApplication(processIdentifier: tracked.pid) else { return false }
        appLog(Log.layout, "layout", "quitting \(tracked.snapshot.appName): #\(windowID) has no close button")
        return app.terminate()
    }
}
