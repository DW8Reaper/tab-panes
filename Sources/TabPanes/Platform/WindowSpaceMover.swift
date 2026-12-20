import AppKit
import TabPanesCore
import TabPanesPlatform

/// Carries a window to another desktop by performing the gesture macOS itself
/// supports: pick the window up, switch desktop while still holding it, put it
/// down.
///
/// **Every private API for this is a silent no-op on macOS 26.** Measured on a
/// foreign window with SIP enabled, all four documented paths returned
/// `kCGErrorSuccess` and moved nothing, 2.5 s of polling later:
/// `CGSMoveWindowsToManagedSpace`, its `SLSMoveWindowsToManagedSpace` twin,
/// `CGSAddWindowsToSpaces` + `CGSRemoveWindowsFromSpaces`, and
/// `CGSSpaceAddWindowsAndRemoveFromSpaces`. Window tags are shut too —
/// `CGSGetWindowTags` reads back zeroes for a foreign window, so the
/// make-it-sticky-then-switch trick cannot work either. Success returns from calls
/// that do nothing is the same trap `CGSManagedDisplaySetCurrentSpace` set, so
/// this class verifies against independent ground truth instead: the per-space
/// on-screen window list, plus the desktop index the switch was aiming at.
///
/// So the gesture is not a fallback, it is the only path. It reuses the desktop
/// chord `SpaceSwitcher` already reads from `com.apple.symbolichotkeys`, which
/// means a desktop with no number bound is out of reach — accepted, and named in
/// the log when it happens.
///
/// Three things make it safe rather than merely clever:
///
/// * **The grab point is verified, not guessed.** In a browser the window's top
///   strip is a row of tabs, and pressing on one tears it out into a new window.
///   Candidate points are hit-tested through AX first, in two tiers: inside the
///   traffic-light band only a known-interactive role is refused, everywhere else
///   only a known-inert one is accepted. `safeGrabPoint` explains why that
///   asymmetry is the safe way round, and why the whitelist alone meant this
///   worked with native-style apps only.
/// * **The press is checked for having taken hold** before the chord is posted: the
///   window's own AX position should follow the small drag. It is a *heuristic*, not a
///   gate — some apps (cmux, whose title bar is an `AXHostingView`) never report the
///   move and are carried perfectly well by hand, so an unproven hold posts the chord
///   anyway and lets the ground truth decide. It used to abandon the gesture there,
///   which protected nothing: the press has already happened by that point.
/// * **The button always comes back up.** Every path out of the press — the drag
///   not taking hold, the switch never arriving, the switch arriving — goes through
///   one `release`, so no failed check can leave a window stuck to the pointer.
///
/// The hold is **polled, not timed**: the first version released on a fixed 0.75 s
/// and the observed result was a desktop that changed with the window left behind,
/// which a fixed delay cannot tell apart from a switch that never happened while the
/// window was held. It now logs the desktop index, the window's frame and whether
/// the window is on this desktop every 100 ms from the chord until the switch lands,
/// which is what turns the next failure into a diagnosis.
final class WindowSpaceMover {
    enum Failure {
        case alreadyMoving
        case noDesktopShortcut(index: Int)
        case noSafeGrabPoint(app: String)
        case pressDidNotTakeHold(app: String)
        case didNotLand(index: Int)
        case dryRun(index: Int)

        var reason: String {
            switch self {
            case .alreadyMoving:
                return "a move is already in progress"
            case .noDesktopShortcut(let index):
                return "desktop \(index) has no “Switch to Desktop \(index)” shortcut enabled in System Settings → Keyboard → Keyboard Shortcuts → Mission Control, and carrying a window needs one keystroke while it is held"
            case .noSafeGrabPoint(let app):
                return "found nowhere safe to take hold of the \(app) window — every candidate point in its title bar is an interactive control, and pressing one would do something other than move the window"
            case .pressDidNotTakeHold(let app):
                return "the \(app) window never followed the pointer and did not come along with the desktop switch either, so the press never took hold of it — try moving it by hand from the strip beside its close button, and if that works this is worth a bug report"
            case .didNotLand(let index):
                return "the window is not on desktop \(index) afterwards"
            case .dryRun(let index):
                return "dry run is on — the window would have been carried to desktop \(index), and nothing was moved"
            }
        }
    }

    private(set) var isMoving = false
    private(set) var lastOutcome: String = "—"

    /// Points covered by our own panels, which must never be pressed: a tab bar
    /// takes the click itself, and a divider band starts a resize.
    var isObstructed: ((CGPoint) -> Bool)?

    private let windows: WindowRegistry
    private let placement: Placement

    // Timings. Every wait is an `await` on the main actor, never a blocking sleep:
    // the main thread also delivers the AX notifications and window-server replies
    // this depends on, and a suspended task leaves it free to.
    private let raiseSettle: TimeInterval = 0.12
    private let dragStep: TimeInterval = 0.025
    /// How long to keep dragging while waiting for the window to be picked up.
    ///
    /// Measured the hard way: a single check at 100 ms refused a TextEdit window that
    /// a longer drag picks up perfectly well. Two drag events (~5 pt) had gone out by
    /// then, which is around the window server's own threshold for starting a window
    /// drag, and the app's AX position had not caught up either. So this waits, and
    /// keeps dragging while it waits.
    private let pickUpTimeout: TimeInterval = 0.60
    /// How often to check whether the switch has happened, while holding the window.
    private let pollInterval: TimeInterval = 0.05
    /// How long to keep holding after the switch is observed, so the window is
    /// dropped on the new desktop rather than mid-transition.
    ///
    /// Measured: releasing too early is exactly how the first working-looking version
    /// failed — the desktop changed and the window stayed behind. Trimmed from 0.30,
    /// not removed, and it is the last thing to shorten further.
    private let holdAfterSwitch: TimeInterval = 0.25
    /// How long to wait for the switch at all. Generous, because the transition is a
    /// full animated slide (measured ~340 ms from chord to observed).
    private let switchTimeout: TimeInterval = 2.0
    private let settleAfterRelease: TimeInterval = 0.20
    /// How far to drag the window to prove it is being dragged, and in what steps.
    ///
    /// Every observed pick-up reported exactly 36 pt, which was 6 steps of 6 pt — so
    /// the cost was as likely the polling latency as the distance. Bigger steps reach
    /// either limit sooner, and the window is put straight back afterwards, so a
    /// larger travel costs nothing visually.
    private let nudge: CGFloat = 60
    private let pickUpStep: CGFloat = 15

    init(windows: WindowRegistry, placement: Placement) {
        self.windows = windows
        self.placement = placement
    }

    /// Carry a window to another desktop, the way a hand would: press its title bar,
    /// drag until it is held, post "Switch to Desktop N", hold until the switch is seen,
    /// release. One `async` function, top to bottom — each wait is an `await` on the
    /// main actor, which suspends without blocking, so the AX notifications and
    /// window-server replies this depends on keep arriving in between.
    ///
    /// - Parameters:
    ///   - index: 1-based desktop number, as Mission Control counts them.
    ///   - landedOnDesktop: the current desktop index, re-read each time it is asked.
    /// - Returns: nil when the window is on desktop `index` afterwards, else why not.
    func move(
        windowID: WindowID,
        toDesktop index: Int,
        landedOnDesktop: () -> Int?
    ) async -> Failure? {
        // Carbon hotkeys auto-repeat while held, and this gesture takes over a
        // second, so re-entry is the normal case rather than the exception.
        guard !isMoving else { return refuse(.alreadyMoving) }
        guard let chord = SpaceSwitcher.desktopShortcut(index) else {
            return refuse(.noDesktopShortcut(index: index))
        }
        guard let tracked = windows.windows[windowID] else { return refuse(.didNotLand(index: index)) }
        let app = tracked.snapshot.appName
        let element = tracked.element
        // Dry run applies here as much as to framing: this gesture presses, drags and
        // switches desktops for real. It was outside the gate until 2026-12-05, which
        // made Dry Run's "nothing is being moved" untrue for exactly this action.
        guard !placement.dryRun else {
            appLog(Log.spaces, "spaces", "DRY RUN would carry \(tracked.snapshot.label) to desktop \(index)")
            return refuse(.dryRun(index: index))
        }

        isMoving = true
        defer { isMoving = false }
        // Our own frame writes and the app's move notifications would otherwise
        // read as the user dragging the window out of its column.
        windows.suppress(pid: tracked.pid, for: 2.5)

        // The press lands on whatever is frontmost at that point, so the window has
        // to be in front of its column-mates before we aim at it — but it usually
        // already is, this acting on the focused window. Skipping the raise *and* its
        // settle when the window is already at the front of the z-order is the
        // cheapest 130 ms in the gesture.
        if windows.zOrder().first != windowID {
            placement.raise(windowID)
            await pause(raiseSettle)
        }

        guard let frame = AXBridge.frame(of: element),
              let accepted = safeGrabPoint(in: frame, element: element, pid: tracked.pid) else {
            return refuse(.noSafeGrabPoint(app: app))
        }
        let grab = accepted.point
        let pointerOrigin = DisplayGeometry.mouseLocationAX
        let before = frame.origin
        let startedFrom = landedOnDesktop()
        // The accepted point's role is named, not only the rejected ones: with a
        // permissive tier in play, "which element did we actually press" is the
        // first question a misbehaving app raises.
        appLog(Log.spaces, "spaces", "move \(WindowNaming.label(id: windowID, appName: app)) desktop \(startedFrom.map(String.init) ?? "?") → \(index): grabbing at \(grab.debugLabel) on \(accepted.role)/\(accepted.subrole), window at \(before.debugLabel)")

        SyntheticInput.warpCursor(to: grab)
        SyntheticInput.postMouse(.leftMouseDown, at: grab)

        // A press alone is not a drag: the window server starts moving a window once
        // the pointer has travelled far enough. Keep dragging, a little further each
        // time, until the window's own position proves it is being carried — a single
        // early check refuses windows that would have come.
        let pickUpDeadline = Date().addingTimeInterval(pickUpTimeout)
        var step = 0
        var holdProven = false
        while true {
            await pause(dragStep)
            step += 1
            let travelled = min(CGFloat(step) * pickUpStep, nudge)
            SyntheticInput.postMouse(.leftMouseDragged, at: grab.offsetBy(dx: travelled, dy: 0))
            if let picked = AXBridge.frame(of: element)?.origin, picked != before {
                // Put it straight back where it was, still held. Otherwise the window
                // rides the whole transition offset by however far it took to pick
                // up, and the layout then snaps it back on arrival — two visible jumps
                // around the one that matters. Dragging back cannot undo the pick-up:
                // the drag session is established, and further motion only moves the
                // window.
                SyntheticInput.postMouse(.leftMouseDragged, at: grab)
                appLog(Log.spaces, "spaces", "#\(windowID) picked up after \(Int(travelled))pt (window went to \(picked.debugLabel), put back to \(before.debugLabel)) — posting \(SpaceSwitcher.describe(chord))")
                holdProven = true
                break
            }
            if Date() >= pickUpDeadline {
                // **Unproven is not the same as unheld, so carry on regardless.**
                // Measured on cmux, which draws its title bar out of an
                // `AXHostingView`: the press was accepted, 60 pt of drag produced no
                // change in the window's AX origin, and the gesture was abandoned —
                // yet doing the same thing by hand (press that same band, hold, press
                // ⌃2) moves the window perfectly. So the app simply never reports the
                // move, and the AX read is a *heuristic* for having hold, not a part
                // of the gesture.
                //
                // Abandoning here also protected nothing: the press has already
                // happened by this point, so there is no damage left to avoid — only
                // a move to lose. The pointer goes back to the grab point first, so
                // the window does not ride the transition offset (the proven path
                // does the same), and then the ground truth decides: the end of this
                // function checks the desktop index *and* that the window is on the
                // new desktop's window list, and reports `pressDidNotTakeHold` when an
                // unproven hold turns out not to have been one.
                SyntheticInput.postMouse(.leftMouseDragged, at: grab)
                appLog(Log.spaces, "spaces", "\(WindowNaming.label(id: windowID, appName: app)): hold not proven after \(Int(travelled))pt (window still at \(AXBridge.frame(of: element)?.origin.debugLabel ?? "?")) — posting \(SpaceSwitcher.describe(chord)) anyway and letting the window list decide")
                break
            }
        }

        SyntheticInput.postKeystroke(keyCode: CGKeyCode(chord.keyCode), flags: chord.flags)
        let switched = await holdUntilSwitched(
            windowID: windowID,
            app: app,
            element: element,
            toDesktop: index,
            grab: grab,
            landedOnDesktop: landedOnDesktop
        )

        SyntheticInput.postMouse(.leftMouseUp, at: grab)
        SyntheticInput.warpCursor(to: pointerOrigin)
        // The drop itself takes a moment to be reflected, and the window list is what
        // says whether the window came along.
        await pause(settleAfterRelease)
        let onDesktop = landedOnDesktop()
        // Every layer, deliberately: the question is only whether this window id is on
        // the new desktop at all.
        let present = OnScreenWindows.all().contains { $0.windowID == windowID }
        appLog(Log.spaces, "spaces", "released #\(windowID): switched=\(switched) desktop=\(onDesktop.map(String.init) ?? "?") windowOnThisDesktop=\(present) holdProven=\(holdProven) frame=\(AXBridge.frame(of: element)?.debugLabel ?? "?")")
        guard switched, onDesktop == index, present else {
            // An unproven hold that did not deliver is the one case where the press
            // really was the problem — say that rather than the vaguer "not on
            // desktop N afterwards".
            return refuse(holdProven ? .didNotLand(index: index) : .pressDidNotTakeHold(app: app))
        }
        lastOutcome = "moved a window to desktop \(index)"
        return nil
    }

    /// Keep the window held until the switch is *seen* to have happened. Returns
    /// whether it was; the caller releases either way.
    ///
    /// The first version released on a fixed timer and the window stayed behind while
    /// the desktop changed. Two things could explain that and a fixed delay can tell
    /// them apart in neither direction, so this polls instead and logs what it sees:
    /// the desktop index and the window's own frame, every `pollInterval`, from the
    /// moment the chord goes out until the switch lands or the timeout expires.
    ///
    /// Each poll also posts a fresh drag event. A real hand holding still sends none,
    /// so this should not be necessary — but it is one line, and it removes "the drag
    /// went idle" from the list of things the log cannot rule out.
    private func holdUntilSwitched(
        windowID: WindowID,
        app: String,
        element: AXUIElement,
        toDesktop index: Int,
        grab: CGPoint,
        landedOnDesktop: () -> Int?
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(switchTimeout)
        var jiggle = 0
        // Polls run every 50 ms; only a *change* is worth a line. The whole gesture
        // is still traceable — grab, pick-up, each desktop the hold observes, and the
        // outcome — without burying the rest of the log.
        var lastLogged: Int??
        while true {
            await pause(pollInterval)
            jiggle += 1
            // Alternate by a point so every event is a real movement.
            SyntheticInput.postMouse(.leftMouseDragged, at: grab.offsetBy(dx: jiggle.isMultiple(of: 2) ? 1 : 0, dy: 0))
            let onDesktop = landedOnDesktop()
            if lastLogged != onDesktop {
                lastLogged = onDesktop
                appLog(Log.spaces, "spaces", "holding #\(windowID): desktop=\(onDesktop.map(String.init) ?? "?") window=\(AXBridge.frame(of: element)?.origin.debugLabel ?? "?")")
            }
            if onDesktop == index {
                // Seen to have landed. Stay held a moment longer so the drop happens
                // on the new desktop rather than mid-transition.
                await pause(holdAfterSwitch)
                return true
            }
            guard Date() < deadline else {
                appLog(Log.spaces, "spaces", "\(WindowNaming.label(id: windowID, appName: app)): desktop never changed to \(index) while the window was held")
                return false
            }
        }
    }

    /// A wait inside the gesture. Nothing cancels a move once the press is down — a
    /// half-finished gesture would leave the mouse button held — so cancellation is
    /// deliberately ignored rather than thrown.
    private func pause(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// Records and logs a refusal, and returns it.
    private func refuse(_ failure: Failure) -> Failure {
        // `alreadyMoving` is the auto-repeat case: it is not news, and recording it
        // would overwrite the outcome of the move still running.
        if case .alreadyMoving = failure {} else {
            lastOutcome = "refused: \(failure.reason)"
            appLog(Log.spaces, "spaces", "move to desktop refused — \(failure.reason)")
        }
        return failure
    }

    // MARK: - Where to take hold of a window

    /// Where the press will go, and what was under it. The role and subrole are
    /// carried out so the log line names the point that was *accepted* — the
    /// rejections were always logged, and on their own they cannot say whether a
    /// later success was luck.
    struct Grab {
        let point: CGPoint
        let role: String
        let subrole: String
    }

    /// Roles that can be pressed and dragged without doing anything else.
    ///
    /// A whitelist, and the rule **everywhere except the traffic-light band**: an
    /// unrecognised role there is treated as unsafe, so a control this list has never
    /// heard of costs a refusal rather than a torn-out tab. See `interactiveRoles`
    /// for the band where the reasoning inverts.
    private static let inertRoles: Set<String> = [
        kAXWindowRole as String,
        kAXStaticTextRole as String,
        kAXImageRole as String,
        kAXToolbarRole as String,
    ]

    /// Roles never to press, used as a **deny-list** inside the traffic-light band.
    ///
    /// The whitelist above was the rule for every candidate, and it is why this only
    /// worked with native-style apps: an app that draws its title bar out of custom
    /// views reports `AXGroup`, `AXUnknown`, `AXSplitGroup`, `AXLayoutArea` or
    /// something app-specific at every point along it, so every candidate was
    /// refused and the move failed with `noSafeGrabPoint` — a beep and nothing else.
    ///
    /// What makes the inversion safe is *where* it applies. These candidates are
    /// derived from the close/minimise/zoom buttons' own AX frames, and those
    /// resolving is the evidence that the app left window controls to the system —
    /// which is exactly the case where the strip beside them is the system's
    /// draggable band. Where no buttons resolve, the app draws its own controls too
    /// and tier 1 does not apply at all, so this is conservative by construction.
    ///
    /// The documented hazard is still covered: browser tabs report `AXRadioButton`
    /// or `AXTab` inside an `AXRadioGroup`/`AXTabGroup`, all four of which are here,
    /// so Firefox's first tab beginning close to the buttons is still refused.
    private static let interactiveRoles: Set<String> = [
        kAXButtonRole as String,
        kAXMenuButtonRole as String,
        kAXPopUpButtonRole as String,
        kAXCheckBoxRole as String,
        kAXRadioButtonRole as String,
        kAXRadioGroupRole as String,
        kAXTabGroupRole as String,
        "AXTab",
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXLink",
        kAXSliderRole as String,
        kAXIncrementorRole as String,
        kAXDisclosureTriangleRole as String,
        kAXScrollBarRole as String,
        kAXMenuItemRole as String,
        kAXCellRole as String,
        kAXRowRole as String,
        kAXTableRole as String,
        kAXOutlineRole as String,
        kAXListRole as String,
        "AXWebArea",
    ]

    /// Candidate points along the window's title bar, and the first one that is
    /// safe, unobstructed and belongs to this window.
    ///
    /// **The strip just right of the traffic lights is the reliable target.** Apps
    /// that draw their own title bar — Firefox, IntelliJ, Electron shells — still
    /// leave the close/minimize/zoom buttons to the system and still keep that band
    /// beside them draggable, which is more than can be said for the middle of the
    /// title bar (a row of tabs in any browser) or its right end (window controls,
    /// profile switchers, a "+"). So the geometry comes from the buttons' own AX
    /// frames: their centre line gives the real title-bar height without assuming
    /// one, and the rightmost button's edge gives a starting x.
    ///
    /// **Two tiers, and the band is the permissive one.** Inside it an unrecognised
    /// role is accepted and only a known-interactive one refused
    /// (`interactiveRoles`); everywhere else the strict whitelist still rules
    /// (`inertRoles`), because that is where a tab strip lives and where a wrong
    /// press is most expensive. The band is tried first, so the permissive tier is
    /// the first choice and the strict one the fallback.
    ///
    /// What keeps the permissive tier safe is the deny-list plus the ground truth at the
    /// end — the desktop index *and* the window being on the new desktop's window list —
    /// and the button always coming back up through the one `release` path. It is
    /// deliberately **not** the pick-up check any more: that turned out to be a heuristic
    /// some apps fail while still moving perfectly (see `move`), and it never protected
    /// anything anyway, since by the time it runs the press has already happened.
    private func safeGrabPoint(in frame: CGRect, element: AXUIElement, pid: pid_t) -> Grab? {
        let buttons = [
            kAXCloseButtonAttribute as String,
            kAXMinimizeButtonAttribute as String,
            kAXZoomButtonAttribute as String,
            "AXFullScreenButton",
        ].compactMap { attribute -> CGRect? in
            guard let button = AXBridge.element(element, attribute),
                  let position = AXBridge.point(button, kAXPositionAttribute as String),
                  let size = AXBridge.size(button, kAXSizeAttribute as String) else { return nil }
            return CGRect(origin: position, size: size)
        }
        let titleBarY = buttons.first.map(\.midY) ?? frame.minY + 12
        /// `permissive` is tier 1: derived from the buttons, so the deny-list applies.
        var candidates: [(point: CGPoint, permissive: Bool)] = []
        if let rightmost = buttons.map(\.maxX).max() {
            // Far enough past the last button not to press it, close enough to stay
            // in the band those apps keep draggable.
            for dx in [CGFloat(24), 56, 88] {
                candidates.append((CGPoint(x: rightmost + dx, y: titleBarY), true))
            }
        }
        candidates += [
            CGPoint(x: frame.midX, y: titleBarY),
            CGPoint(x: frame.midX - frame.width / 4, y: titleBarY),
            CGPoint(x: frame.maxX - 24, y: titleBarY),
            CGPoint(x: frame.minX + 100, y: titleBarY),
        ].map { ($0, false) }

        var rejected: [String] = []
        defer {
            if !rejected.isEmpty {
                appLog(Log.spaces, "spaces", "grab candidates rejected: \(rejected.joined(separator: ", "))")
            }
        }
        let targetWindowID = AXBridge.windowID(of: element)
        for (point, permissive) in candidates where frame.contains(point) {
            guard isObstructed?(point) != true else {
                rejected.append("\(point.debugLabel) under our own panel")
                continue
            }
            guard let hit = AXBridge.element(atPointAX: point),
                  let role = AXBridge.string(hit, kAXRoleAttribute as String) else {
                rejected.append("\(point.debugLabel) is nothing")
                continue
            }
            let safe = permissive
                ? !Self.interactiveRoles.contains(role)
                : Self.inertRoles.contains(role)
            guard safe else {
                rejected.append("\(point.debugLabel) is \(role)\(permissive ? " (interactive)" : " (not inert)")")
                continue
            }
            // A point can hit the right kind of element belonging to the wrong
            // window — an overlapping palette, or our own panel. The hit element is
            // usually a child, so resolve it to its window before comparing.
            let hitWindowID = AXBridge.element(hit, kAXWindowAttribute as String)
                .flatMap(AXBridge.windowID(of:)) ?? AXBridge.windowID(of: hit)
            if let hitWindowID {
                guard hitWindowID == targetWindowID else {
                    rejected.append("\(point.debugLabel) belongs to #\(hitWindowID)")
                    continue
                }
            } else {
                // No window id at all, which a plain `AXGroup` in a custom title bar
                // very often has. Refusing that outright was the second half of the
                // "only native-style apps" symptom. Same application is enough here:
                // the point is inside this window's own frame, and our own panels are
                // already excluded above.
                guard AXBridge.pid(of: hit) == pid else {
                    rejected.append("\(point.debugLabel) has no window id and belongs to another process")
                    continue
                }
            }
            return Grab(
                point: point,
                role: role,
                subrole: AXBridge.string(hit, kAXSubroleAttribute as String) ?? "no subrole"
            )
        }
        return nil
    }
}

private extension CGPoint {
    func offsetBy(dx: CGFloat, dy: CGFloat) -> CGPoint {
        CGPoint(x: x + dx, y: y + dy)
    }

    var debugLabel: String { "(\(Int(x)), \(Int(y)))" }
}
