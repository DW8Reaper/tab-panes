import AppKit
import TabPanesCore
import TabPanesPlatform

/// Ties the model to the screen: decides which windows belong to which column,
/// asks the pure `LayoutEngine` for geometry, applies it through `Placement`,
/// and keeps the tab bars in sync.
///
/// Everything it does is scoped to the **active** space of each display. Other
/// spaces' membership is remembered but never reconciled, because their windows
/// are not on screen and would otherwise look closed.
final class TabController {
    private let store: ConfigStore
    private let displays: DisplayRegistry
    private let spaces: SpaceRegistry
    private let windows: WindowRegistry
    private let placement: Placement
    private let dragMonitor: DragMonitor
    private let spaceMover: WindowSpaceMover
    private let sleepWake: SleepWakeMonitor

    /// Pane membership, focus and claims per space — see `SpaceModel`, which owns the
    /// rules for changing them. Survives space switches within a session and is
    /// persisted as identities for the next launch.
    private var model = SpaceModel()
    private var layouts: [SpaceKey: LayoutResult] = [:]
    /// Spaces whose membership has been seeded from disk, so a restore never
    /// overwrites live state on a later refresh.
    private var restoredSpaces: Set<SpaceKey> = []

    /// Every panel we draw. Headers are one per *band* per display (see `TabBarPanel`),
    /// dividers one per divider (`ColumnDividerPanel`), placeholders one per empty pane
    /// (`EmptyPanePanel`) — none is one panel per display, for click-through reasons.
    /// `unowned`: the controller owns this, so it never outlives the controller.
    private lazy var furniture = Furniture(
        makeTabBar: { [unowned self] in makeTabPanel(for: $0) },
        makeDivider: { [unowned self] in makeDividerPanel(for: $0) },
        snapshot: { [unowned self] in windows.snapshot(of: $0) },
        isManuallySized: { [unowned self] in placement.isManuallySized($0) }
    )

    private let persistDelay = Debouncer()
    private let frameVerification = KeyedDebouncer<SpaceKey>()
    private let spaceSettle = Debouncer()
    /// When the active space last changed. Raising is suppressed for a moment
    /// afterwards no matter which code path asks for it — AX notifications arrive
    /// mid-transition, and a raise then activates an app that may still belong to
    /// the space being left, bouncing the user straight back to it.
    private var lastSpaceChange = Date.distantPast
    private let spaceQuietPeriod: TimeInterval = 0.4
    /// Redraws the furniture once a floating window stops moving; see
    /// `handleUserMovedWindow`.
    private let furnitureFollow = Debouncer()
    /// Redraws the tab labels once a burst of renames stops. Terminals retitle on
    /// every command and a build can retitle continuously; one redraw per burst.
    private let titleFollow = Debouncer()
    /// Pending after a deliberate raise; see `raiseAfterRefresh`.
    private let focusEchoSettle = Debouncer()
    /// Long enough for every echo of two raises to arrive — the 2026-12-05 log shows
    /// eight focus notifications inside 52 ms — and short enough that the tab bar
    /// catches up with a real Cmd-Tab before anyone notices.
    private let focusEchoInterval: TimeInterval = 0.3

    /// The pause across sleep, lock and display changes — see `SuspensionGate`.
    private lazy var gate: SuspensionGate = {
        let gate = SuspensionGate(sleepWake: sleepWake, displays: displays, spaces: spaces)
        gate.onSuspend = { [unowned self] in didSuspend() }
        gate.onResume = { [unowned self] reason in didResume(reason: reason) }
        gate.onChanged = { [unowned self] in onSuspensionChanged?() }
        return gate
    }()
    /// The display set as of the last change, so a resolution or Dock change can be
    /// told from a display arriving or leaving.
    private var knownDisplayUUIDs: Set<String> = []
    private var rehomeSummary = "not re-homed this session"

    /// Window and tab drags — see `DragCoordinator`.
    private lazy var drags = DragCoordinator(
        host: self,
        displays: displays,
        furniture: furniture,
        metrics: { [unowned self] in store.configuration.metrics }
    )
    /// One-shot guard so losing Accessibility permission is logged once, not on
    /// every refresh.
    private var hasReportedLostTrust = false

    /// Fired after any model change, for the menu and the inspector.
    var onModelChanged: (() -> Void)?
    /// Fired when the app pauses or resumes, so the status item and the restore
    /// prompt follow.
    var onSuspensionChanged: (() -> Void)?
    /// Fired with `WindowSpaceMover.Failure.reason` when a desktop move is refused,
    /// so the sentence reaches the screen instead of only the log. A refusal used to
    /// be a beep and nothing else, which is no help at all with an app that cannot
    /// be picked up.
    var onMoveFailed: ((String) -> Void)?
    /// Fired when a tab is right-clicked, with the tab's window and the display whose
    /// header it was on. The palette is not layout furniture, so `TabController` does
    /// not own it — `onMoveFailed` is the existing precedent for handing a UI decision
    /// back up. The display travels with it because the palette's desktop and pane rows
    /// must describe *that* display, not the one owning the menu bar.
    var onTabContextMenu: ((WindowID, String) -> Void)?
    /// Switch `display` to a desktop and report whether it landed — `SpaceSwitcher`,
    /// which the app delegate owns. Used to go back for a dragged tab's window.
    var switchDesktop: ((Int, DisplayInfo) async -> Bool)?

    init(
        store: ConfigStore,
        displays: DisplayRegistry,
        spaces: SpaceRegistry,
        windows: WindowRegistry,
        placement: Placement,
        dragMonitor: DragMonitor,
        spaceMover: WindowSpaceMover,
        sleepWake: SleepWakeMonitor
    ) {
        self.store = store
        self.displays = displays
        self.spaces = spaces
        self.windows = windows
        self.placement = placement
        self.dragMonitor = dragMonitor
        self.spaceMover = spaceMover
        self.sleepWake = sleepWake
    }

    // MARK: - Lifecycle

    func start() {
        windows.onChange = { [weak self] in self?.refresh(reason: "windows changed") }
        windows.onFocusChanged = { [weak self] windowID in self?.handleFocusChanged(windowID) }
        windows.onUserMovedWindow = { [weak self] windowID in self?.handleUserMovedWindow(windowID) }
        windows.onTitleChanged = { [weak self] windowID in self?.handleTitleChanged(windowID) }
        spaces.onActiveSpaceChanged = { [weak self] in self?.spaceDidChange() }
        displays.onChange = { [weak self] in self?.handleDisplayChange() }
        sleepWake.onSuspend = { [weak self] reason in self?.gate.suspend(reason: reason) }
        sleepWake.onWakeSignal = { [weak self] _ in self?.gate.recheck() }

        dragMonitor.windowLocator = { [weak self] point in self?.windows.window(at: point) }
        dragMonitor.frameProvider = { [weak self] windowID in
            guard let element = self?.windows.element(of: windowID) else { return nil }
            return AXBridge.frame(of: element)
        }
        dragMonitor.isDraggable = { [weak self] windowID in
            // A floating tab's window is the user's to place: dragging it over a pane is
            // not a drop. Its tab is what moves it between panes.
            guard let self else { return false }
            return isTabEligible(windowID) && !floatingTabs.contains(windowID)
        }
        // Our own panels must never be pressed by the desktop-move gesture: a tab
        // bar would take the click as a tab activation, a divider band would start
        // a column resize.
        spaceMover.isObstructed = { [weak self] pointAX in self?.furniture.covers(pointAX) ?? false }
        dragMonitor.onDragBegan = { [weak self] windowID, point in self?.drags.windowDragBegan(windowID, at: point) }
        dragMonitor.onDragMoved = { [weak self] windowID, point in self?.drags.windowDragMoved(windowID, to: point) }
        dragMonitor.onDragEnded = { [weak self] windowID, point in self?.drags.windowDragEnded(windowID, at: point) }

        windows.start()
        knownDisplayUUIDs = Set(displays.displays.map(\.uuid))
        refresh(reason: "startup")
    }

    func stop() {
        windows.stop()
        dragMonitor.stop()
        sleepWake.stop()
        gate.stop()
        furniture.hideAll()
        persistMembership()
    }

    // MARK: - Core refresh

    /// Whether the current space on a display is a fullscreen/tiled app space,
    /// which must be left strictly alone — no framing, no tab bar.
    ///
    /// The authoritative answer comes from space enumeration, but that needs a
    /// private symbol. The fallback works from what is on screen: a window
    /// reporting `AXFullScreen` on this display can only be on the current space,
    /// because windows on other spaces are not listed.
    private func isFullscreenSpace(on display: DisplayInfo) -> Bool {
        if spaces.currentSpaceIsFullscreen(onDisplay: display) { return true }
        return windows.allSnapshots.contains { snapshot in
            snapshot.isFullscreen && displays.display(for: snapshot.frame)?.uuid == display.uuid
        }
    }

    /// Whether `display`'s current space is ours — see `SpaceStatus`. Every "is this
    /// space managed" question goes through here, Diagnostics' included.
    func status(on display: DisplayInfo, key: SpaceKey) -> SpaceStatus {
        SpaceStatus(
            mode: store.configuration.settings(for: key).mode,
            isFullscreen: isFullscreenSpace(on: display)
        )
    }

    /// The layout of `display`'s current space, if that space is managed *and* has
    /// been laid out. Both halves: `layouts[key]` is what `refresh` decided last
    /// pass, the status is what is true now, and a pass between the two must not
    /// draw furniture or take a drop on a space that has just stopped being ours.
    func managedLayout(on display: DisplayInfo) -> (key: SpaceKey, layout: LayoutResult)? {
        let key = spaces.currentKey(onDisplay: display)
        guard status(on: display, key: key).isManaged, let layout = layouts[key] else { return nil }
        return (key, layout)
    }

    /// Called whenever the active space changes.
    ///
    /// Two things must happen before anything else. The window inventory is
    /// per-space — everything cached belongs to the space we just left — so it is
    /// re-read first. And no window is raised during the transition: raising
    /// activates the owning app, and activating an app whose active window lives on
    /// another space makes macOS switch straight back to it. That is exactly the
    /// bounce that made a tabbed space impossible to stay on.
    func spaceDidChange() {
        lastSpaceChange = Date()
        windows.refresh()
        refresh(reason: "space changed", allowRaise: false)
        scheduleSpaceSettle(reason: "space settled")
    }

    /// How long after a space change (or a resume) the transition is taken to be over.
    /// Past the ~340 ms animation, so the re-read sees the space the user landed on.
    private static let spaceSettleDelay: TimeInterval = 0.45

    /// Re-read the inventory and focus once the transition is over, then lay out again.
    /// Shared by a space change and a resume: whatever macOS focused meanwhile is what
    /// the user is looking at, and `adoptFocusAfterSpaceChange` raises nothing.
    private func scheduleSpaceSettle(reason: String) {
        spaceSettle.schedule(after: Self.spaceSettleDelay) { [weak self] in
            guard let self else { return }
            windows.refresh()
            adoptFocusAfterSpaceChange()
            refresh(reason: reason)
        }
    }

    /// Take whatever macOS has actually focused as the model's active tab, once
    /// the space transition has settled.
    ///
    /// Cmd-Tab to an app on *another* space does two things at once: the space
    /// changes and the app activates. The activation notification therefore
    /// arrives inside the space quiet period, where `handleFocusChanged`
    /// deliberately drops it — following an activation mid-transition is what used
    /// to bounce the user straight back out. Nothing re-read focus afterwards, so
    /// the model never heard about it and the tab bar went on highlighting
    /// whichever window was active on that space last time.
    ///
    /// Reading focus once here closes that gap without reopening the bounce. The
    /// switch has already happened; this only records what is on screen and raises
    /// nothing. It runs *before* the settling refresh on purpose, so
    /// `reconcileZOrder` sees the corrected model and leaves the newly focused
    /// window alone instead of raising the stale one back over it. The stacks it
    /// needs already exist — the immediate `refresh` at the top of `spaceDidChange`
    /// seeds them.
    private func adoptFocusAfterSpaceChange() {
        guard let focused = focusedWindowID() else { return }
        applyFocus(focused)
    }

    func refresh(reason: String, allowRaise: Bool = true) {
        // Permission can be revoked while running. Without it every AX call
        // fails silently, so stop rather than churn.
        guard AXBridge.isTrusted else {
            if !hasReportedLostTrust {
                hasReportedLostTrust = true
                appLog(Log.app, "app", "Accessibility permission is no longer granted — window management stopped")
                furniture.hideAll()
                onModelChanged?()
            }
            return
        }
        hasReportedLostTrust = false
        // The single gate. Every route into the model funnels through here —
        // AX notifications, space changes, display changes, and the 2 s
        // `WindowRegistry` safety-net timer, which is an entry point all of its
        // own: gating only the display path would have been undercut within two
        // seconds of a wake, which is the whole failure this exists to prevent.
        // `stacks`, `layouts`, `focusedPane` and `restoredSpaces` are left
        // untouched — the pre-sleep membership is the thing being protected.
        guard !gate.ignores(refresh: reason) else { return }
        performRefresh(reason: reason, allowRaise: allowRaise)
    }

    private func performRefresh(reason: String, allowRaise: Bool) {
        displays.refresh()
        spaces.refresh()
        let configuration = store.configuration
        // Applies to every caller, including the AX-notification path that fires
        // while a space transition is still in flight.
        let mayRaise = allowRaise && Date().timeIntervalSince(lastSpaceChange) > spaceQuietPeriod
        // The display set goes quiet before macOS has finished putting windows back,
        // so for a while after a resume membership keeps following geometry instead
        // of `reconcile`'s blind adoption. Idempotent: a pass where every window is
        // already in the right place changes nothing at all.
        if isRestoringWindows, rehome(reason: "still restoring", reenumerate: false) {
            // Only when it actually moved something: this runs on every refresh of
            // the grace period, and a line per refresh would bury the ones that
            // matter.
            appLog(Log.layout, "layout", rehomeSummary)
        }

        for display in displays.displays {
            let key = spaces.currentKey(onDisplay: display)
            let settings = configuration.settings(for: key)

            // A native space, or a fullscreen one, is left completely untouched —
            // no framing, no tab bar, no raise.
            guard status(on: display, key: key).isManaged else {
                furniture.tabBars.hide(on: display.uuid)
                furniture.dividers.hide(on: display.uuid)
                furniture.emptyPanes.hide(on: display.uuid)
                layouts[key] = nil
                continue
            }

            let eligible = eligibleWindows(on: display, key: key)
            // The live tree is the authority for a space's shape from here on —
            // `stacks` carries it, and `settings.layout` is where it is saved. There
            // is deliberately no sync back from the config: two copies of the shape
            // are exactly what folding `columnCount` into `layout` removed.
            var paneStacks = model[key] ?? seedStacks(for: key, settings: settings, eligible: eligible)
            paneStacks.reconcile(
                withLiveWindows: eligible.map(\.windowID),
                adoptNew: configuration.adoptNewWindows,
                floating: floatingTabs,
                frontToBack: floatingTabs.isEmpty ? [] : windows.zOrder()
            )
            model.update(key, to: paneStacks)

            let layout = LayoutEngine.compute(LayoutInput(
                visibleFrame: display.visibleFrame,
                stacks: paneStacks,
                metrics: configuration.metrics
            ))
            layouts[key] = layout

            placement.apply(layout)
            if mayRaise { reconcileZOrder(layout) }
            furniture.show(scene(on: display, key: key, layout: layout))
            scheduleFrameVerification(for: key, layout: layout)
        }

        releaseClaimsIfSettled()
        let live = Set(windows.windows.keys)
        placement.forgetAll(except: live)
        // A held window that closed is never asked about again, so `isTabEligible`
        // cannot end its hold; this is where it goes. (Off this space counts too: the
        // hold is re-earned the next time the window is seen with a dialog up.)
        for windowID in heldThroughFlip.subtracting(live) {
            heldThroughFlip.remove(windowID)
            appLog(Log.layout, "layout", "\(windowLabel(windowID)) left the screen while holding its tab")
        }
        // A member on another desktop is off screen, not gone.
        floatingTabs = floatingTabs.filter { live.contains($0) || model.owner(of: $0) != nil }
        schedulePersist()
        onModelChanged?()
        appLog(Log.layout, "layout", "refresh (\(reason))")
    }

    /// A claim is spent as soon as the window's frame agrees with the space that
    /// claimed it: from then on ordinary geometry keeps it there.
    ///
    /// It deliberately does not expire on a timer or after one pass. An app can
    /// take several verification passes to accept a frame — Firefox needs a staged
    /// write per pass — and any refresh in the middle of that would still find the
    /// window standing on the display it came from and evict it again, which is the
    /// bug this exists to prevent. Released per window, so a wake that moved
    /// several does not release them all on the first one to arrive.
    private func releaseClaimsIfSettled() {
        model.releaseClaims { windowID, key in
            // A window that has gone has nothing left to claim.
            guard let snapshot = windows.snapshot(of: windowID) else { return true }
            guard let display = displays.display(for: snapshot.frame) else { return false }
            return spaces.currentKey(onDisplay: display) == key
        }
    }

    /// Give windows that did not take their frame immediately one delayed retry.
    ///
    /// Some toolkits (Firefox's, notably) apply an AX resize asynchronously, so
    /// the frame read right after the request is still the old one. One retry a
    /// third of a second later is enough, and `Placement` remembers where each app
    /// settled so this never becomes a loop.
    /// The delay between verification passes — and so the delay `FrameStrategy.staged`
    /// gets between its two writes, since the main thread cannot block. The "0.35 s
    /// pass" the divider and placeholder comments refer to.
    static let verificationPassInterval: TimeInterval = 0.35

    private func scheduleFrameVerification(for key: SpaceKey, layout: LayoutResult, pass: Int = 0) {
        // Bounded, but generous enough for the whole ladder: four atomic
        // strategies, then several staged passes. The loop stops as soon as
        // nothing is pending, so the cap only matters for an app that never
        // settles.
        guard pass < 12 else { return }
        frameVerification.schedule(key, after: Self.verificationPassInterval) { [weak self] in
            guard let self, layouts[key] == layout else { return }
            placement.verifyPending(layout)
            refreshTabPanels()
            if placement.hasPendingWork {
                scheduleFrameVerification(for: key, layout: layout, pass: pass + 1)
            }
        }
    }

    /// First time we see a space, take its shape and its membership from disk.
    ///
    /// `paneTree()` is called exactly once here and the result kept: for a space
    /// with nothing saved it generates fresh pane ids, so calling it twice would
    /// hand out two different trees.
    private func seedStacks(for key: SpaceKey, settings: SpaceSettings, eligible: [WindowSnapshot]) -> ColumnStacks {
        let tree = settings.paneTree()
        let persisted = settings.layout?.windowsByPane() ?? [:]
        guard restoredSpaces.insert(key).inserted, !persisted.isEmpty else {
            return ColumnStacks(tree: tree)
        }
        let restored = MembershipRestore.stacks(from: persisted, tree: tree, live: eligible)
        appLog(Log.layout, "layout", "restored \(restored.allWindows.count) window(s) into \(restored.paneCount) pane(s) for \(key)")
        return restored
    }

    /// `#1373 cmux`, from whatever the registry still knows — see `WindowNaming.label`.
    func windowLabel(_ windowID: WindowID) -> String {
        WindowNaming.label(id: windowID, appName: windows.snapshot(of: windowID)?.appName)
    }

    /// Raise each pane's active window only when it is not already in front of
    /// its pane-mates. Keeps AX traffic proportional to actual change, and
    /// means clicking a covered window (which the focus handler records) does not
    /// get undone on the next refresh.
    ///
    /// Only between the windows we frame. A floating tab's window covers its pane-mates
    /// or does not, wherever the user put it — and a dialog its app keeps in front would
    /// have the pane's own window raised, and its app activated, on every refresh.
    private func reconcileZOrder(_ layout: LayoutResult) {
        // One window-server round trip for all panes, rather than one each.
        var zOrder: [WindowID]?
        for pane in layout.panes {
            guard let active = pane.activeWindow, !floatingTabs.contains(active) else { continue }
            let members = Set(pane.windows).subtracting(floatingTabs)
            guard members.count > 1 else { continue }
            let order = zOrder ?? windows.zOrder()
            zOrder = order
            // If the window is not in the on-screen list it is on another space.
            // Raising it would activate its app and drag the whole desktop over
            // there — never do that as a side effect of a layout refresh.
            guard order.contains(active) else { continue }
            guard order.first(where: { members.contains($0) }) != active else { continue }
            placement.raise(active)
            // The raise changes z-order, so the cached snapshot is now stale.
            zOrder = nil
        }
    }

    // MARK: - Window eligibility

    /// Which windows this display's current space may lay out.
    ///
    /// Normally that is decided by geometry — whichever display holds most of a
    /// window. The exception is a window whose space has been set explicitly
    /// (`SpaceModel.claims`): its frame has not caught up yet, so for that window the
    /// claim decides, and it counts as belonging to the claiming space and to no
    /// other. Without that, a window dropped across a display boundary — or moved
    /// between displays by a wake — is evicted by the very next reconcile and
    /// re-adopted by the space it came from.
    private func eligibleWindows(on display: DisplayInfo, key: SpaceKey) -> [WindowSnapshot] {
        return windows.allSnapshots
            .filter { isTabEligible($0.windowID) }
            .filter { snapshot in
                if let claimed = model.claims[snapshot.windowID] { return claimed == key }
                return displays.display(for: snapshot.frame)?.uuid == display.uuid
            }
            // Stable order so adoption is deterministic between refreshes.
            .sorted { $0.windowID < $1.windowID }
    }

    func snapshot(of windowID: WindowID) -> WindowSnapshot? { windows.snapshot(of: windowID) }

    /// Framing strategies learned per app at runtime — the quirk table, built from
    /// what actually worked rather than from a hard-coded list.
    func learnedStrategyReport() -> [String] {
        placement.learnedStrategies
            .filter { $0.value != .sizeThenPosition }
            .map { "\($0.key) → \($0.value)" }
            .sorted()
    }

    /// Apps that would not accept the frame we asked for — the per-app quirk
    /// list, discovered at runtime rather than guessed at.
    func stubbornWindowReport() -> [String] {
        placement.unfilledWindows.compactMap { windowID in
            guard let snapshot = windows.snapshot(of: windowID) else { return nil }
            let wanted = layouts.values
                .compactMap { $0.frame(for: windowID) }
                .first
            return "\(snapshot.label) — has \(snapshot.frame.debugLabel)"
                + (wanted.map { ", wanted \($0.debugLabel)" } ?? "")
        }.sorted()
    }

    /// Eligible on its own attributes, a pane member holding its tab through a
    /// change a modal dialog can cause — `WindowClassifier.keepsMembership` — or a
    /// floating window the user wants a tab for (`getsFloatingTab`). The hold is
    /// logged on the way in and out, since it is otherwise invisible.
    func isTabEligible(_ windowID: WindowID) -> Bool {
        guard var snapshot = windows.snapshot(of: windowID) else { return false }
        let classifier = store.configuration.classifier
        var classification = classifier.classify(snapshot)
        // A floating tab is not a flipped window: two dialogs of one app would otherwise
        // each hold the other's tab, setting or no setting.
        let held = !classification.isTabEligible
            && model.owner(of: windowID) != nil
            && !floatingTabs.contains(windowID)
            && classifier.keepsMembership(classification, appShowsAnotherWindow: appShowsUntabbedWindow(besides: snapshot))
        // About to end a hold for want of a dialog: the snapshot may be the stale one.
        // The window server drops a closed dialog before the owner's AX attributes have
        // been re-read, so the cached snapshot still says `AXDialog` — observed
        // 2026-12-05, which floated both IntelliJ windows out of their pane for one
        // refresh the instant the dialog closed. Read it fresh before deciding.
        if !held, heldThroughFlip.contains(windowID), model.owner(of: windowID) != nil,
           classifier.keepsMembership(classification, appShowsAnotherWindow: true) {
            // Whatever it says now is the answer: tabbable again ends the hold the
            // ordinary way, still flipped with no dialog up floats it.
            windows.refreshSnapshot(of: windowID)
            if let fresh = windows.snapshot(of: windowID) {
                snapshot = fresh
                classification = classifier.classify(fresh)
            }
        }
        if held, heldThroughFlip.insert(windowID).inserted {
            appLog(Log.layout, "layout", "\(windowLabel(windowID)) keeps its tab though it now reads as \(Self.describe(classification.floatReason))")
        } else if !held, heldThroughFlip.remove(windowID) != nil {
            // Name what actually ended the hold. "Tabbable again" when the window was in
            // fact minimized points the debugging the wrong way.
            let why = classification.isTabEligible
                ? "reads as tabbable again"
                : model.owner(of: windowID) == nil
                    ? "has left its pane"
                    : classifier.keepsMembership(classification, appShowsAnotherWindow: true)
                        ? "has no dialog left to blame for \(Self.describe(classification.floatReason)) — floating it"
                        : "stops holding its tab: \(Self.describe(classification.floatReason))"
            appLog(Log.layout, "layout", "\(windowLabel(windowID)) \(why)")
        }
        if classification.isTabEligible { floatingTabs.remove(windowID) }
        if classification.isTabEligible || held { return true }
        // The mark outlasts a no: with the setting just switched off, the window is still a
        // member until its space is reconciled, and must not pass for a held one meanwhile.
        guard classifier.getsFloatingTab(snapshot) else { return false }
        // Framed until now, perhaps: a hand size or a pending retry means nothing any more.
        if floatingTabs.insert(windowID).inserted { placement.forget(windowID) }
        return true
    }

    /// Whether the window's app has another on-screen, normal-level window in no pane —
    /// the dialog or sheet that could be blocking it. Read from the window server rather
    /// than the registry, because a sheet has its own window number but is not among the
    /// app's AX windows, so the registry never tracks it. Only reached for a pane member
    /// whose classification flipped, so the read is rare.
    private func appShowsUntabbedWindow(besides snapshot: WindowSnapshot) -> Bool {
        OnScreenWindows.normal().contains { other in
            other.pid == snapshot.pid
                && other.windowID != snapshot.windowID
                && (model.owner(of: other.windowID) == nil || floatingTabs.contains(other.windowID))
        }
    }

    private static func describe(_ reason: FloatReason?) -> String {
        reason.map(String.init(describing:)) ?? "?"
    }

    /// Whether this window is in a pane only by the hold above. The inspector says so,
    /// since the raw classification it prints would otherwise read as "floating".
    func isHoldingTab(_ windowID: WindowID) -> Bool { heldThroughFlip.contains(windowID) }

    /// Windows whose tab is a floating one: in a pane for its tab, never framed, and to
    /// everything asking about the screen rather than the tabs, still a floating window.
    private var floatingTabs: Set<WindowID> = [] {
        didSet { placement.unframed = heldThroughFlip.union(floatingTabs) }
    }

    /// Members currently holding their tab through a flip. Mirrored into
    /// `Placement.unframed`, which says why.
    private var heldThroughFlip: Set<WindowID> = [] {
        didSet { placement.unframed = heldThroughFlip.union(floatingTabs) }
    }

    /// The windows on `display`'s current desktop that no pane frames — with a floating tab
    /// or none — and that the user could lose behind the panes.
    private func floatingWindows(on display: DisplayInfo) -> [WindowSnapshot] {
        let classifier = store.configuration.classifier
        return windows.allSnapshots.filter {
            (model.owner(of: $0.windowID) == nil || floatingTabs.contains($0.windowID))
                && classifier.isListedAsFloating($0)
                && displays.display(for: $0.frame)?.uuid == display.uuid
        }
    }

    /// Bring an app's floating windows to the front, from the headers' menu.
    private func raiseFloatingApp(_ id: String, onDisplayUUID displayUUID: String) {
        guard !gate.isSuspended, let display = displays.display(uuid: displayUUID) else { return }
        let members = Dictionary(
            floatingWindows(on: display).filter { FloatingApp.id(of: $0) == id }.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // Read from the on-screen list now, not when the menu opened: raising a window
        // that has since gone to another desktop would take the user there.
        let stack = windows.zOrder().compactMap { members[$0] }
        guard let front = stack.first else {
            appLog(Log.layout, "layout", "floating menu: \(id) has no window left on this desktop")
            return EdgeFeedback.beep()
        }
        appLog(Log.layout, "layout", "floating menu: raised \(front.label) (\(stack.count) window(s))")
        // Back to front, so they keep their order. Activating the app is not enough: it
        // brings only the main window forward and leaves the rest behind the panes.
        for window in stack.reversed() { placement.raise(window.windowID) }
    }

    /// The user's on-screen, normal-level windows front to back, and whether each is
    /// tabbed — framed in a pane, so not a floating tab, which the furniture goes under
    /// like any dialog. One window-server read.
    private func windowStack() -> [(windowID: WindowID, frame: CGRect, isTabbed: Bool)] {
        windows.zOrder().compactMap { windowID in
            guard let snapshot = windows.snapshot(of: windowID) else { return nil }
            return (windowID, snapshot.frame, model.owner(of: windowID) != nil && !floatingTabs.contains(windowID))
        }
    }

    /// Float reasons for the inspector: why each on-screen window is not tabbed.
    func classificationReport() -> [(snapshot: WindowSnapshot, classification: WindowClassification)] {
        let classifier = store.configuration.classifier
        return windows.allSnapshots
            .sorted { ($0.appName, $0.title) < ($1.appName, $1.title) }
            .map { ($0, classifier.classify($0)) }
    }

    // MARK: - Space / display context

    /// The display keyboard actions apply to.
    var activeDisplay: DisplayInfo? { spaces.activeDisplay ?? displays.main }

    var activeKey: SpaceKey? {
        activeDisplay.map { spaces.currentKey(onDisplay: $0) }
    }

    func settingsForActiveSpace() -> SpaceSettings? {
        activeKey.map { store.configuration.settings(for: $0) }
    }

    func stacks(for key: SpaceKey) -> ColumnStacks? { model[key] }

    // MARK: - Mode and shape

    func setMode(_ mode: SpaceMode, for key: SpaceKey) {
        store.mutate { $0.updateSettings(for: key) { $0.mode = mode } }
        if mode == .native {
            // Leaving tabbed mode hides the furniture but deliberately does not
            // restore window frames: the user asked for native behaviour, and
            // moving their windows again would be one more surprise.
            let displayUUID = key.displayUUID
            furniture.tabBars.hide(on: displayUUID)
            furniture.dividers.hide(on: displayUUID)
            furniture.emptyPanes.hide(on: displayUUID)
        }
        appLog(Log.layout, "layout", "space \(key) → \(mode.rawValue)")
        refresh(reason: "mode changed")
    }

    // MARK: - Structural pane actions
    //
    // These are the only way to shape a space. There is deliberately no "make N
    // columns" action any more: it rebuilt the root as a flat row, so it silently
    // discarded every nested split, and the header buttons do the same job in place
    // without destroying anything. A fresh tabbed space starts at
    // `SpaceSettings.default`'s two columns and is shaped from there.

    /// A new empty pane immediately after `paneID`, along `axis`.
    ///
    /// The two header buttons are the same call with different axes — see `PaneAxis`
    /// for why the user's "Split horizontally" is `.vertical` here. A refusal at the
    /// axis's cap beeps: the user asked for something reasonable and this split is
    /// full, and a silent no-op reads as a dropped click.
    func insertPane(after paneID: PaneID, axis: PaneAxis, key: SpaceKey) {
        guard !gate.isSuspended, var paneStacks = model[key] else { return }
        switch paneStacks.insertPane(after: paneID, axis: axis) {
        case .inserted:
            model.update(key, to: paneStacks)
            appLog(Log.layout, "layout", "new \(axis.rawValue) pane after \(paneStacks.logLabel(of: paneID)) of \(key)")
            schedulePersist()
            refresh(reason: "pane added")
        case .atCapacity:
            appLog(Log.layout, "layout", "refused a \(axis.rawValue) pane: that split already holds \(axis.maximumChildren)")
            EdgeFeedback.beep()
        case .refused:
            break
        }
    }

    /// Remove a pane; its tabs join the previous pane in reading order, or the next
    /// when it was first. Refused for the only pane, which is also why the header
    /// does not offer the button there.
    func closePane(_ paneID: PaneID, key: SpaceKey) {
        guard !gate.isSuspended, var paneStacks = model[key] else { return }
        let label = paneStacks.logLabel(of: paneID)
        // Captured before the close, because afterwards they are indistinguishable
        // from the heir's own tabs.
        let moved = paneStacks.windows(inPane: paneID)
        guard paneStacks.closePane(paneID) else { return }
        model.update(key, to: paneStacks)
        // These windows have moved to another pane's frame, and a hand size chosen
        // for the pane that just went cannot apply — while the mark stands `setFrame`
        // skips the window entirely, so it would never reach its new pane at all.
        // Only the ones that moved: the heir's own tabs keep whatever the user set.
        for windowID in moved { placement.clearManualSize(windowID) }
        // `model.update` drops a focus naming the pane that just went, and
        // `effectiveFocusedPane` picks one up from z-order.
        appLog(Log.layout, "layout", "closed \(label) of \(key)")
        schedulePersist()
        refresh(reason: "pane closed")
    }

    // MARK: - Tab activation

    /// The tab-switch path. Records the new active window, then raises it.
    /// Nothing is moved or resized.
    ///
    /// - Parameter source: what asked for it, for the log. Every tab switch is logged
    ///   with the pane it happened in and the tab it replaced, for the reason every
    ///   hotkey firing is: it separates "the click never reached us" from "the switch
    ///   ran and the window did not come forward", which is most of the work in
    ///   diagnosing a tab that looks stuck. The sources — a tab bar, its overflow
    ///   menu, the status menu, a keyboard walk, and a drag — are otherwise indistinguishable in a log.
    func activateTab(_ windowID: WindowID, source: String = "click") {
        // Raising while paused is exactly what must not happen: the tab bars are
        // hidden, so this can only be a stale click or a menu item, and the window
        // may well be on a display that is on its way out.
        guard !gate.isSuspended else { return }
        // Resolve the space from the window itself rather than assuming the
        // active one. A tab bar on a second display belongs to that display's
        // space, and clicking it must work without focus having moved there first.
        guard let key = model.owner(of: windowID), var paneStacks = model[key] else { return }
        guard let pane = paneStacks.pane(of: windowID) else { return }
        let previous = paneStacks.activeWindow(inPane: pane)
        paneStacks.promote(windowID)
        model.update(key, to: paneStacks)
        model.focus(pane, in: key)
        let transition = previous == windowID || previous == nil
            ? "\(windowLabel(windowID)) (already active)"
            : "\(windowLabel(previous!)) → \(windowLabel(windowID))"
        appLog(Log.layout, "layout", "tab \(source): \(transition) in \(paneStacks.logLabel(of: pane)) of \(key)")
        placement.raise(windowID)
        refreshTabPanels()
        schedulePersist()
        onModelChanged?()
    }

    // MARK: - Tab closing

    /// Close a tab's window: presses the window's own close button so the app runs its
    /// normal close handling — including a save sheet, which the user may still cancel.
    ///
    /// Three gestures reach here — a tab's close button, middle-click on a tab, and the
    /// palette's `Close tab` row — and `closeTabOnMiddleClick` gates only the middle-click,
    /// at its own call site in
    /// `makeTabPanel`. A row that silently does nothing because of a preference about a
    /// different gesture is the worst kind of dead menu item.
    ///
    /// **The column model is left alone.** The window is dropped by the ordinary
    /// disappearance path (`kAXUIElementDestroyedNotification`, or the safety-net
    /// poll) once it has really gone, and `ColumnStacks.remove` already reveals
    /// the right neighbour. Removing the tab here would make a cancelled close
    /// leave a live window with no tab.
    func closeTab(_ windowID: WindowID) {
        // Pressing a close button is a mutation of a foreign window like any other,
        // and the paused state is defined as touching none of them.
        guard !gate.isSuspended else { return }
        // Rejects a stale id from a panel that has not been repainted yet, the
        // same way `activateTab` does.
        guard model.owner(of: windowID) != nil else { return }
        guard let snapshot = windows.snapshot(of: windowID) else { return }

        if placement.close(windowID) {
            // The tab is *not* removed here — a save sheet may still be cancelled — so
            // this line and the window's later disappearance are two separate events,
            // and their absence is how a cancelled close is told from a lost one.
            appLog(Log.layout, "layout", "close tab: pressed the close button of \(windowLabel(windowID))")
            return
        }

        // No close button. Quitting the app is the only remaining way to get rid
        // of the window, and that is a much bigger action than the gesture
        // promises, so anything with more than one window asks first.
        //
        // The count comes from AX, never from `WindowRegistry`: the registry is
        // built from the on-screen window list, which is per-space, so it would
        // under-report an app holding windows on other desktops — and those get
        // closed too.
        let others = AXBridge.windows(ofApplication: snapshot.pid).count
        appLog(Log.layout, "layout", "\(snapshot.label) has no close button (\(others) window(s))")
        guard others > 1 else {
            if !placement.quitApplication(owning: windowID) { EdgeFeedback.beep() }
            return
        }
        // Off the event dispatch: a modal loop must not run inside the panel's
        // own mouse handling.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.confirmQuit(appName: snapshot.appName, windowCount: others) else { return }
            if !placement.quitApplication(owning: windowID) { EdgeFeedback.beep() }
        }
    }

    /// We are an `LSUIElement` agent and never frontmost, so an alert put up
    /// without activating first can open *behind* the app it is asking about.
    private func confirmQuit(appName: String, windowCount: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Close \(appName)?"
        alert.informativeText = """
        This window has no close button, so the only way to close it is to quit \
        \(appName) — which will close its other \(windowCount - 1) window\(windowCount == 2 ? "" : "s") too.
        """
        // Cancel first, so it is the default and Return does the harmless thing.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit \(appName)")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// - Parameter displayUUID: the display whose header was clicked. Omitted for
    ///   keyboard actions, which act on the display that owns the menu bar.
    func focusPane(_ paneID: PaneID, onDisplayUUID displayUUID: String? = nil) {
        // Raises a window, so the same rule as `activateTab`: never while paused.
        guard !gate.isSuspended else { return }
        let resolved = displayUUID
            .flatMap { displays.display(uuid: $0) }
            .map { spaces.currentKey(onDisplay: $0) } ?? activeKey
        guard let key = resolved, let paneStacks = model[key],
              paneStacks.tree.contains(paneID) else { return }
        model.focus(paneID, in: key)
        let active = paneStacks.activeWindow(inPane: paneID)
        appLog(Log.layout, "layout", "pane focus: \(paneStacks.logLabel(of: paneID)) of \(key) → \(active.map(windowLabel) ?? "empty, nothing raised")")
        if let active {
            placement.raise(active)
        }
        refreshTabPanels()
        onModelChanged?()
    }

    // MARK: - Directional keyboard actions

    /// Move focus one window along the flat left-to-right order over every tab of
    /// every column — see `ColumnStacks.allWindows`.
    ///
    /// Scoped to `activeKey`, the display owning the menu bar: that is what "the
    /// current display" means for a keyboard action, as opposed to the display a
    /// tab-bar click came from or the one under the pointer.
    ///
    /// Returns false at either end of the order, so the caller can beep rather
    /// than wrap. See `managedStacks` for the one case that reports success while
    /// doing nothing.
    @discardableResult
    func focusAdjacentTab(forward: Bool) -> Bool {
        // Silent while paused, the same idiom as a native or fullscreen space: the
        // action does not apply, and Carbon hotkeys auto-repeat, so a beep per press
        // on a held key would be a burst of noise.
        guard !gate.isSuspended else { return true }
        guard let key = activeKey, let paneStacks = managedStacks(key) else { return true }
        let direction = forward ? "right" : "left"
        guard let current = currentWindow(in: paneStacks, key: key) else {
            appLog(Log.layout, "layout", "focus \(direction): nothing focused to start from in \(key)")
            return false
        }
        guard let next = paneStacks.adjacentWindow(to: current, forward: forward) else {
            // Off the end of this display: carry on into the next one's flat order.
            let action = "focus \(direction): \(windowLabel(current)) is at the \(direction) end of the tab order"
            guard let neighbour = neighbourSpace(forward: forward, action: action) else { return false }
            guard let entry = neighbour.stacks.entryWindow(forward: forward) else {
                // The beep's own explanation. A caller that beeps and a log that says
                // nothing is the combination that reads as a dropped keystroke.
                appLog(Log.layout, "layout", "\(action), and \(neighbour.display.name) has no tabs to focus")
                return false
            }
            activateTab(entry, source: "focus \(direction) onto \(neighbour.display.name)")
            return true
        }
        // Promotes, raises, moves the focused column and refreshes the bars —
        // and, being a tab switch, changes no geometry.
        activateTab(next, source: "focus \(direction)")
        return true
    }

    /// Carry the focused window one step along the same order, crossing into the
    /// adjacent pane at a boundary, and keep it focused.
    @discardableResult
    func moveFocusedWindow(forward: Bool) -> Bool {
        guard !gate.isSuspended else { return true }
        guard let key = activeKey, var paneStacks = managedStacks(key) else { return true }
        let direction = forward ? "right" : "left"
        guard let moved = currentWindow(in: paneStacks, key: key) else {
            appLog(Log.layout, "layout", "move \(direction): nothing focused to move in \(key)")
            return false
        }
        let from = paneStacks.pane(of: moved).map { paneStacks.logLabel(of: $0) } ?? "no pane"
        guard paneStacks.shift(moved, forward: forward) else {
            // Off the end of this display: into the near end of the next one's order —
            // its first pane's front going right, its last pane's back going left, just
            // as `shift` crosses a pane boundary. `assign` is the cross-display drop's
            // path, so the claim that keeps geometry from evicting it comes with it.
            let action = "move \(direction): \(windowLabel(moved)) \(from) is at the \(direction) end of the tab order"
            guard let neighbour = neighbourSpace(forward: forward, action: action),
                  let pane = neighbour.stacks.entryPane(forward: forward) else { return false }
            assign(moved, toPane: pane, key: neighbour.key, slot: forward ? 0 : nil,
                   source: "move \(direction) onto \(neighbour.display.name)")
            return true
        }
        model.update(key, to: paneStacks)
        model.focus(paneStacks.pane(of: moved), in: key)
        let to = paneStacks.pane(of: moved).map { paneStacks.logLabel(of: $0) } ?? "no pane"
        // Names both panes even when they are the same one: a move *within* a pane is a
        // reorder of its tabs, and "nothing happened" is the other thing it could be.
        appLog(Log.layout, "layout", "move \(direction): \(windowLabel(moved)) \(from) → \(to) of \(key)")
        // Crossing a pane changes the window's frame, so this genuinely needs a
        // full refresh and not just a repaint of the bars.
        refresh(reason: "window moved along the tab order")
        // Shift → refresh → raise, in that order; see `raiseAfterRefresh`.
        raiseAfterRefresh(moved)
        return true
    }

    /// The display beside the active one in the direction of travel, and its current
    /// desktop — for focus and move once they run out of tabs. "Beside" is the
    /// arrangement in System Settings › Displays, read from the displays' frames
    /// (`DisplayNeighbours`: anything further over, nearest first).
    ///
    /// Nil, with the reason logged under `action`, when there is no display that way
    /// or its desktop is native or fullscreen: the walk **stops there rather than
    /// skipping past it**, matching how the order already stops at its ends, and a
    /// window is never carried onto a desktop we do not manage. The caller beeps; the
    /// line is that beep's explanation.
    private func neighbourSpace(
        forward: Bool,
        action: String
    ) -> (display: DisplayInfo, key: SpaceKey, stacks: ColumnStacks)? {
        let direction = forward ? "right" : "left"
        guard let source = activeDisplay,
              let uuid = DisplayNeighbours.adjacent(
                  to: source.uuid,
                  among: displays.displays.map { (id: $0.uuid, frame: $0.frame) },
                  forward: forward
              ),
              let display = displays.display(uuid: uuid) else {
            appLog(Log.layout, "layout", "\(action), and there is no display to the \(direction)")
            return nil
        }
        let key = spaces.currentKey(onDisplay: display)
        guard let paneStacks = managedStacks(key) else {
            let shows = status(on: display, key: key) == .fullscreen ? "a fullscreen app" : "a native desktop"
            appLog(Log.layout, "layout", "\(action), and \(display.name) to the \(direction) shows \(shows)")
            return nil
        }
        return (display, key, paneStacks)
    }

    /// Carry the focused window to a named desktop, and go with it.
    ///
    /// The move itself is a synthetic version of the gesture macOS supports —
    /// `WindowSpaceMover` explains why nothing else works. Everything here is the
    /// bookkeeping around it:
    ///
    /// * The desktop is **absolute**, not a step. The relative version this replaced
    ///   clamped at the ends of the desktop list, so desktop 1 → 4 was three
    ///   separate gestures; the palette names the destination instead
    ///   (`UI/ActionPalettePanel.swift`). An index outside the desktop list, or the
    ///   one already showing, is refused rather than clamped — a "move" to where the
    ///   window already is would hold it for the full `switchTimeout` waiting for a
    ///   desktop change that can never come.
    /// * Focus follows the window because the gesture takes the window with the
    ///   user: holding it through the switch means we arrive on the target desktop
    ///   with that window in hand and still frontmost.
    /// * On arrival it joins the pane at the **same place in the flat order** it
    ///   left, clamped to what the target desktop has. Deliberately positional and
    ///   not by `PaneID`: pane ids are per space, so the source desktop's pane
    ///   simply does not exist on the target. A desktop with fewer panes puts the
    ///   window in its last one rather than leaving it unmanaged — and `assign` is
    ///   also what takes it out of the old desktop's panes.
    ///
    /// Unlike focus and move, this is allowed on a **native** desktop: it does not
    /// need a pane model at either end, and "send this window next door" is
    /// exactly as meaningful there. A fullscreen space is still refused — its window
    /// cannot be dragged anywhere.
    /// - Parameter windowID: the window to carry, when the caller has already
    ///   resolved and *named* one. The palette must pass it: it shows the app and
    ///   title in its header, and by the time a row runs, our own panel has been the
    ///   frontmost thing on screen — so re-resolving from AX focus here could move a
    ///   different window than the one the user was told about. Nil keeps the
    ///   original behaviour for any caller acting on "whatever is focused".
    /// - Parameter display: which display's desktop list `index` counts along. The
    ///   palette must pass the display its rows were **built** from: opened by
    ///   right-clicking a tab it is the display that header is on, and counting the
    ///   menu-bar display's desktops instead would send the window somewhere the user
    ///   was never shown. Nil keeps the keyboard meaning — the display owning the menu
    ///   bar (`CLAUDE.md`, *Three notions of "which display"*).
    @discardableResult
    func moveFocusedWindow(
        toDesktop index: Int,
        carrying windowID: WindowID? = nil,
        on display: DisplayInfo? = nil
    ) -> Bool {
        // Doubly wrong while paused: the gesture drags a real window through a real
        // desktop transition, and it would be doing it on a desktop still being
        // rebuilt around it.
        guard !gate.isSuspended else { return true }
        guard let display = display ?? activeDisplay else { return true }
        let sourceKey = spaces.currentKey(onDisplay: display)
        // Native is fine — a window can be sent from a desktop we leave alone — but a
        // fullscreen app owns its space and its window is not ours to carry.
        guard status(on: display, key: sourceKey) != .fullscreen else { return true }
        guard let windowID = windowID ?? windowToMoveToAnotherSpace(on: display, key: sourceKey) else { return false }

        spaces.refresh()
        let count = spaces.userSpaceCount(onDisplay: display)
        guard let current = spaces.currentUserSpaceIndex(onDisplay: display), count > 0 else {
            appLog(Log.spaces, "spaces", "cannot move a window to another desktop: the current desktop is unknown")
            return false
        }
        guard index >= 1, index <= count, index != current else { return false }

        let sourcePosition = model[sourceKey]?.column(of: windowID)
        // A task on the main actor, like everything here: the gesture suspends between
        // steps, and the model is touched again only once it has finished.
        Task { [weak self] in
            guard let self else { return }
            let failure = await spaceMover.move(windowID: windowID, toDesktop: index) {
                self.spaces.refresh()
                return self.spaces.currentUserSpaceIndex(onDisplay: display)
            }
            guard let failure else {
                return adoptWindowArrivedFromAnotherSpace(windowID, on: display, position: sourcePosition)
            }
            // Both, not either: the beep is what tells the hands the keystroke landed,
            // and the sentence is what says why nothing moved. A refusal that only
            // beeps is the symptom this replaced.
            EdgeFeedback.beep()
            onMoveFailed?(failure.reason)
        }
        return true
    }

    /// What a desktop move would carry, for a UI that has to *name* it before the
    /// user commits. The same resolution the move itself uses — and the palette then
    /// hands the answer back through `carrying:`, so it cannot promise one window and
    /// move another.
    func windowToCarry() -> WindowSnapshot? {
        guard let display = activeDisplay else { return nil }
        let key = spaces.currentKey(onDisplay: display)
        guard let windowID = windowToMoveToAnotherSpace(on: display, key: key) else { return nil }
        return windows.snapshot(of: windowID)
    }

    /// The desktop showing on the display owning the menu bar, and how many that
    /// display has. Read-only, for building the palette's rows.
    var activeDesktopIndex: Int? {
        activeDisplay.flatMap { spaces.currentUserSpaceIndex(onDisplay: $0) }
    }

    var activeDesktopCount: Int {
        activeDisplay.map { spaces.userSpaceCount(onDisplay: $0) } ?? 0
    }

    /// What a desktop move should act on. Falls back to whatever AX says is focused,
    /// because this action is offered on native desktops too, where there is no
    /// column model to resolve a target from.
    private func windowToMoveToAnotherSpace(on display: DisplayInfo, key: SpaceKey) -> WindowID? {
        if let paneStacks = managedStacks(key), let resolved = currentWindow(in: paneStacks, key: key) {
            return resolved
        }
        guard let focused = focusedWindowID() else { return nil }
        // A dialog or an app's internal pane is never what the user means by "this
        // window", and moving one would leave its parent behind.
        return isTabEligible(focused) ? focused : nil
    }

    private func adoptWindowArrivedFromAnotherSpace(_ windowID: WindowID, on display: DisplayInfo, position: Int?) {
        // The inventory is per-space and we are on a different one now.
        windows.refresh()
        let key = spaces.currentKey(onDisplay: display)
        guard status(on: display, key: key).isManaged else {
            // Native or fullscreen desktop: nothing to join, and the old desktop's membership is
            // dropped by its own reconcile the next time it is on screen.
            refresh(reason: "window arrived on a native desktop")
            return
        }
        refresh(reason: "window arrived from another desktop")
        guard let position, let paneStacks = model[key] else { return }
        let clamped = max(0, min(paneStacks.paneCount - 1, position))
        guard let pane = paneStacks.paneID(at: clamped) else { return }
        assign(windowID, toPane: pane, key: key, source: "arrived from another desktop")
    }

    /// The pane model of a space we are actually managing, or nil for a native
    /// or fullscreen one.
    ///
    /// Membership outlives a switch to native mode, so `model[key]` alone is not
    /// the test. `layouts[key]` is: `refresh` clears it for exactly the spaces it
    /// leaves alone, so this stays in step with that decision rather than
    /// re-deriving it. Callers report *success* for a nil result — the action does
    /// not apply on a space that is not ours, and beeping on every press there
    /// would be noise rather than information.
    private func managedStacks(_ key: SpaceKey) -> ColumnStacks? {
        managed(key)?.stacks
    }

    /// The pane model and layout of a space we are managing, for anything that needs
    /// both — the palette's pane list, the inspector's diagram and dump. Keyed rather
    /// than per display, so it follows `layouts[key]` alone; see `managedStacks`.
    func managed(_ key: SpaceKey) -> (stacks: ColumnStacks, layout: LayoutResult)? {
        guard let layout = layouts[key], let paneStacks = model[key] else { return nil }
        return (paneStacks, layout)
    }

    /// The window a directional action starts from: whatever is focused, mapped
    /// onto its pane window; failing that the focused pane's active tab, and
    /// failing that the first tab in the flat order.
    private func currentWindow(in paneStacks: ColumnStacks, key: SpaceKey) -> WindowID? {
        if let resolved = resolvedFocusTarget(in: paneStacks),
           paneStacks.pane(of: resolved) != nil {
            return resolved
        }
        if let pane = model.focusedPane[key],
           let active = paneStacks.activeWindow(inPane: pane) {
            return active
        }
        return paneStacks.allWindows.first
    }

    /// Put a window into a column of a given space, from a drop.
    ///
    /// A drop onto **another display** is the case that needs care, and the reason
    /// this is more than one line. Two things fought it:
    ///
    /// * Membership is keyed per space, and nothing else takes a window out of its
    ///   old space's stacks — so both spaces claimed it and both laid it out.
    /// * The window is still standing where the user let go of it, which is usually
    ///   mostly on the display it came from. Eligibility is decided by which display
    ///   holds most of a window's frame, so the reconcile inside the very next
    ///   refresh judged it a stranger to the space it had just been dropped on and
    ///   evicted it, while the old space still recognised it and framed it back into
    ///   its old pane. The drop looked like it had simply been ignored.
    ///
    /// The assignment is the user's explicit intent, so it outranks the geometry
    /// (`SpaceModel.claims`) until the window has actually reached its new pane, after
    /// which geometry agrees on its own.
    /// - Parameter source: what asked for it, for the log — a drop, the palette, or a
    ///   window arriving from another desktop. One line per membership change, whichever
    ///   of the three it was.
    /// - Parameter slot: where among the pane's tabs, as a gap between tabs as drawn
    ///   (`ColumnStacks.assign(_:to:slot:)`); nil appends, which is what a drop on the
    ///   pane body and the palette both mean.
    func assign(_ windowID: WindowID, toPane paneID: PaneID, key: SpaceKey, slot: Int? = nil, source: String = "drop") {
        // A tab lives on the display its window is on. Any other window follows its tab
        // across by being framed there; this one would stay behind.
        if floatingTabs.contains(windowID),
           let frame = windows.snapshot(of: windowID)?.frame,
           let display = displays.display(for: frame), display.uuid != key.displayUUID {
            appLog(Log.layout, "layout", "\(source): \(windowLabel(windowID)) floats on \(display.name), so its tab stays there")
            return EdgeFeedback.beep()
        }
        let fromPane = model[key]?.pane(of: windowID)
        // Named from whichever space holds it, so a window arriving from another
        // display's panes is not logged as "unmanaged" — the space is added only then.
        let from = model.owner(of: windowID).flatMap { owner in
            model[owner].flatMap { stacks in
                stacks.pane(of: windowID).map { stacks.logLabel(of: $0) + (owner == key ? "" : " of \(owner)") }
            }
        }
        // A window lives in exactly one pane of one space; `SpaceModel.assign` takes
        // it out of wherever it was, including another display's space.
        guard let left = model.assign(windowID, to: paneID, in: key, slot: slot),
              let paneStacks = model[key] else { return }
        for otherKey in left {
            appLog(Log.layout, "layout", "\(windowLabel(windowID)) left \(otherKey)")
        }
        let position = slot.flatMap { _ in paneStacks.windows(inPane: paneID).firstIndex(of: windowID) }
            .map { ", tab \($0 + 1) of \(paneStacks.windows(inPane: paneID).count)" } ?? ""
        appLog(Log.layout, "layout", "\(source): \(windowLabel(windowID)) \(from ?? "unmanaged") → \(paneStacks.logLabel(of: paneID))\(position) of \(key)")
        // Asking for a *different* pane is asking for that pane's frame, so a hand size
        // the user set earlier no longer applies — and while it stood, `setFrame` would
        // skip the window and its frame would never reach the new pane at all. A
        // reorder within the pane asked for nothing of the sort.
        if fromPane != paneID || !left.isEmpty { placement.clearManualSize(windowID) }
        refresh(reason: "window assigned to pane")
        raiseAfterRefresh(windowID)
    }

    /// A tab was dropped on a pane: put its window there, at `slot`.
    ///
    /// **A tab drag does not move the window**, and across a desktop switch that
    /// matters: the window is still on the desktop the drag started on. Assigning it
    /// regardless — what this did on 2026-12-05 — put it in a pane of a desktop it was
    /// not on, and left it claimed there and unmanaged where it actually was. So a
    /// window that is not on screen is *fetched*: back to its own desktop, then carried
    /// here by `WindowSpaceMover`'s hold-and-switch gesture, and only then assigned.
    /// Two transitions, which is the cost of the only mechanism that moves a window
    /// between desktops at all (`CLAUDE.md`, *No private API can move a foreign window*).
    func dropTab(_ windowID: WindowID, toPane paneID: PaneID, key: SpaceKey, slot: Int?) {
        guard !windows.zOrder().contains(windowID) else {
            return assign(windowID, toPane: paneID, key: key, slot: slot, source: "tab drag")
        }
        spaces.refresh()
        guard let display = displays.display(uuid: key.displayUUID),
              let target = spaces.userSpaceIndex(of: key, onDisplay: display),
              let owner = model.owner(of: windowID),
              let source = spaces.userSpaceIndex(of: owner, onDisplay: display),
              let switchDesktop else {
            // Another display's desktop, or one we cannot number: the gesture switches
            // one display's desktops, so it has no way to get there.
            appLog(Log.layout, "layout", "tab drag: \(windowLabel(windowID)) is on a desktop it cannot be carried from — nothing changed")
            EdgeFeedback.beep()
            onMoveFailed?("That window is on a desktop of another display, so it cannot be carried here from its tab — drag the window itself instead.")
            return
        }
        appLog(Log.layout, "layout", "tab drag: \(windowLabel(windowID)) is on desktop \(source) — fetching it to desktop \(target)")
        Task { [weak self] in
            guard let self else { return }
            guard await switchDesktop(source, display) else {
                EdgeFeedback.beep()
                onMoveFailed?("Could not go back to desktop \(source) for that window.")
                return
            }
            // The raise inside the gesture activates an app, and doing that straight
            // after a transition is how the endless space bounce happened — so wait out
            // the same quiet period every other raise path respects.
            try? await Task.sleep(for: .seconds(spaceQuietPeriod))
            // The inventory is per space and the window was absent from it until now;
            // the gesture looks it up there.
            windows.refresh()
            let failure = await spaceMover.move(windowID: windowID, toDesktop: target) {
                self.spaces.refresh()
                return self.spaces.currentUserSpaceIndex(onDisplay: display)
            }
            if let failure {
                EdgeFeedback.beep()
                onMoveFailed?(failure.reason)
                return
            }
            assign(windowID, toPane: paneID, key: key, slot: slot, source: "tab drag")
        }
    }

    /// Remove a window from tabbing without excluding its whole app. Searches
    /// every space, because a window can be dragged onto a different display
    /// than the one whose pane it belongs to.
    func detach(_ windowID: WindowID) {
        // Whatever a drop claimed for this window, the user has since changed their
        // mind. Leaving the claim standing would have the next refresh re-adopt the
        // window into the space it was just taken out of.
        let changed = model.detach(windowID)
        placement.forget(windowID)
        guard changed else { return }
        refresh(reason: "window detached")
    }

    private func focusedWindowID() -> WindowID? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXBridge.applicationElement(pid: app.processIdentifier)
        guard let focused = AXBridge.element(appElement, kAXFocusedWindowAttribute as String) else { return nil }
        return AXBridge.windowID(of: focused)
    }

    /// The window a keyboard action should act on. If the frontmost window is one
    /// an app exposes for its own internal tabs or a dialog, act on that app's real
    /// window instead — moving a cmux pane or a Preferences sheet into a pane is
    /// never what the user meant.
    private func resolvedFocusTarget(in paneStacks: ColumnStacks) -> WindowID? {
        guard let focused = focusedWindowID() else { return nil }
        if isTabEligible(focused) { return focused }
        if let mapped = paneWindow(for: focused, in: paneStacks) { return mapped }
        guard let pid = windows.snapshot(of: focused)?.pid else { return nil }
        return windows.allSnapshots.first { $0.pid == pid && isTabEligible($0.windowID) }?.windowID
    }

    // MARK: - Reacting to the user

    /// The user brought some window forward. Follow them: record it as its
    /// pane's active window so the model matches what is on screen and the
    /// next refresh does not fight the click.
    /// Maps a focused window onto the pane window it belongs to.
    ///
    /// Some apps expose their own internal tabs or panes as separate AX windows
    /// with a non-standard subrole — cmux reports each terminal pane as an
    /// `AXDialog` sitting at a real size and position. Those must never become
    /// tabs of ours (the classifier floats them), but focusing one clearly means
    /// "I am working in that app", so it resolves to the app's window that *is* in
    /// a pane of ours. The same logic makes an app's dialog keep its parent's tab
    /// highlighted instead of blanking the selection.
    private func paneWindow(for windowID: WindowID, in paneStacks: ColumnStacks) -> WindowID? {
        if paneStacks.pane(of: windowID) != nil { return windowID }
        guard let pid = windows.snapshot(of: windowID)?.pid else { return nil }
        return paneStacks.allWindows.first { !floatingTabs.contains($0) && windows.snapshot(of: $0)?.pid == pid }
    }

    /// The space and pane window a focus change refers to.
    ///
    /// Resolved from the *window*, not from the active display: an app activated
    /// on a second display has to update that display's tab bar, and with only
    /// `activeKey` to go on the change was simply dropped.
    private func resolvePaneWindow(_ windowID: WindowID) -> (key: SpaceKey, windowID: WindowID)? {
        if let key = model.owner(of: windowID) {
            return (key, windowID)
        }
        // Not a pane window itself — an app's dialog or internal pane. Map it onto
        // the app's window that *is* in a pane of ours, by the one rule for that.
        for (key, paneStacks) in model.stacks {
            if let mapped = paneWindow(for: windowID, in: paneStacks) { return (key, mapped) }
        }
        return nil
    }

    /// The notification path. Application-activation notifications also arrive mid
    /// space-transition, and following one then would promote a window belonging to
    /// the space being left, giving the next raise a reason to bounce the user back
    /// to it — the same trap the raise paths already guard against. What that guard
    /// skips is picked up by `adoptFocusAfterSpaceChange` once the switch settles.
    private func handleFocusChanged(_ focusedWindowID: WindowID) {
        // Whatever else this is, the front window changed — an app was activated, a tab
        // raised — and activation brings all of that app's windows forward over our
        // furniture. Re-ordered first, before any guard below can return.
        furnitureFollow.schedule(after: 0.05) { [weak self] in self?.refreshTabPanels() }
        guard Date().timeIntervalSince(lastSpaceChange) > spaceQuietPeriod else { return }
        // Echoes of our own raises; the settle re-reads the real focus once they stop.
        guard !focusEchoSettle.isPending else { return }
        applyFocus(focusedWindowID)
    }

    /// A window renamed itself. Its snapshot already holds the new title; only the
    /// headers draw it, so they are all that is redrawn — no layout, no raise. A
    /// window in no pane changes nothing anyone can see.
    private func handleTitleChanged(_ windowID: WindowID) {
        guard !gate.isSuspended, model.owner(of: windowID) != nil else { return }
        titleFollow.schedule(after: 0.2) { [weak self] in self?.refreshTabPanels() }
    }

    /// Raise the window the user just moved, after the refresh that moved it.
    ///
    /// Not redundant: the vacated pane has a new active window, and `reconcileZOrder`
    /// inside that refresh raises it — activating *its* app and taking focus off the
    /// window the user moved. This raise puts focus back, so the screen ends right.
    ///
    /// The model did not, until 2026-12-05. Each of the two raises activates an app,
    /// each activation sends three focus notifications (app activated, focused window,
    /// main window), and they arrive interleaved: the log showed eight `focus followed`
    /// lines alternating Calendar / Safari inside 52 ms, and in one burst the *last* to
    /// land named the window the user had moved away from — so the tab bar marked the
    /// wrong pane as focused while the right window sat in front. Those notifications
    /// are echoes of what we did, not news, so they are ignored until they stop, and
    /// then the real AX focus is read once and applied. A Cmd-Tab by the user inside
    /// that window is not lost — the re-read is what picks it up.
    private func raiseAfterRefresh(_ windowID: WindowID) {
        placement.raise(windowID)
        focusEchoSettle.schedule(after: focusEchoInterval) { [weak self] in
            guard let self, let focused = focusedWindowID() else { return }
            applyFocus(focused)
        }
    }

    /// Record a focused window as its pane's active tab. Changes no geometry and
    /// raises nothing — it only makes the model agree with the screen.
    private func applyFocus(_ focusedWindowID: WindowID) {
        guard let (key, windowID) = resolvePaneWindow(focusedWindowID),
              var paneStacks = model[key],
              let pane = paneStacks.pane(of: windowID) else { return }
        // Moving focus to a pane's *already active* window still changes which
        // pane is focused, and the tab bars have to show that — so this is not a
        // no-op the way it looks.
        let paneChanged = model.focusedPane[key] != pane
        let activeChanged = paneStacks.activeWindow(inPane: pane) != windowID
        model.focus(pane, in: key)

        if activeChanged {
            paneStacks.promote(windowID)
            model.update(key, to: paneStacks)
            schedulePersist()
        }
        guard paneChanged || activeChanged else { return }
        // Cmd-Tab, Cmd-`, or a click straight on a window: the model followed the screen
        // rather than the other way round. Worth a line because this path had no
        // observer at all until 2026-07-26 and the symptom was a tab bar highlighting a
        // window the user had left — logged only when something actually changed, so an
        // app switch back and forth does not fill the tail.
        appLog(Log.layout, "layout", "focus followed: \(windowLabel(windowID)) in \(paneStacks.logLabel(of: pane)) of \(key)"
            + (activeChanged ? "" : " (same tab, different pane)"))
        refreshTabPanels()
        onModelChanged?()
    }

    /// A window was moved or resized by the user (not by us).
    ///
    /// Two outcomes. Pulled away from its pane: let it go, because dragging a
    /// window out is how you remove it from a pane. Resized *within* its pane:
    /// remember that, so the size survives the next refresh instead of being
    /// snapped back — and light the refit button on the pane's header, which is both
    /// the way to undo it and the only sign that a manual size is in effect.
    private func handleUserMovedWindow(_ windowID: WindowID) {
        guard !drags.isDragging else { return }
        // Not the user at all while paused: macOS itself moves windows between
        // displays as it restores them, and every one of those moves reads as a
        // window dragged out of its column. This path mutates membership directly
        // through `detach`, so gating `refresh` alone would not have saved it.
        guard !gate.isSuspended else { return }
        // A window we do not tab moved — a dialog being dragged about. Membership has
        // nothing to say about it, but the furniture's order may: a new anchor window
        // under it. Coalesced, because a move arrives as a burst of notifications.
        // A floating tab's window is the same, except that its tab follows it to another
        // display: the refresh reconciles it out of one and into the other.
        let owner = model.owner(of: windowID)
        if owner == nil || floatingTabs.contains(windowID) {
            if let owner, let frame = windows.snapshot(of: windowID)?.frame,
               let display = displays.display(for: frame), display.uuid != owner.displayUUID {
                windows.notifyChanged()
            }
            furnitureFollow.schedule(after: 0.05) { [weak self] in self?.refreshTabPanels() }
            return
        }
        // And not the user for a while *after* a resume either. This is how the one
        // window that got away was lost: macOS moved it to the reconnected display
        // after the pause had ended, so it read as a drag out of its column, was
        // detached, and the next `reconcile` re-adopted it into the emptiest pane
        // of the space it had landed on. Following the move by geometry is the whole
        // point of the re-home, so route it there instead.
        //
        // Nothing is given up by not detaching here for those seconds: a real drag
        // out is committed by `DragCoordinator.windowDragEnded`, and this path is the fallback for when the
        // drag monitor missed one. `windows.notifyChanged` rather than `refresh`
        // directly, to reuse the existing coalescer — a restore arrives as a burst.
        if isRestoringWindows {
            windows.notifyChanged()
            return
        }
        guard let key = activeKey, let paneStacks = model[key],
              let pane = paneStacks.pane(of: windowID),
              let layout = layouts[key],
              let paneRect = layout.pane(pane)?.rect,
              let actual = windows.snapshot(of: windowID)?.frame else { return }
        // Detach only when the window has genuinely left its pane, not merely
        // when its frame differs from the target. Terminal quantises to character
        // cells and Firefox reports a stale frame right after a resize; both would
        // otherwise be ejected from their pane for doing nothing wrong.
        guard LayoutEngine.isDetached(windowFrame: actual, from: paneRect) else {
            // Still in its pane, so this is a hand resize (or nudge) and not a
            // drag out. Ignore the app simply reporting where we already put it:
            // Terminal settles on its own character-cell grid and Firefox lands a
            // staged write late, both after suppression has expired, and neither
            // is the user reaching for the resize corner.
            guard !placement.matchesLastApplied(windowID, frame: actual) else { return }
            guard placement.markManuallySized(windowID) else { return }
            appLog(Log.layout, "layout", "\(windowLabel(windowID)) resized by hand in \(paneStacks.logLabel(of: pane)) — keeping \(actual.debugLabel)")
            refreshTabPanels()
            onModelChanged?()
            return
        }
        appLog(Log.layout, "layout", "\(windowLabel(windowID)) moved out of \(paneStacks.logLabel(of: pane)) — detaching")
        detach(windowID)
    }

    private func handleDisplayChange() {
        // Panels for displays that went away must go with them.
        furniture.forget(displaysOtherThan: Set(displays.displays.map(\.uuid)))
        pruneStateForDepartedDisplays()

        // A display appearing or disappearing means waiting. This used to refresh
        // synchronously, with raising allowed and no settle pass — unlike the
        // structurally identical `spaceDidChange`, which has both. A wake or an
        // unlock brings the displays back one at a time over several seconds and
        // macOS moves windows between them the whole while, so reacting to each
        // intermediate state re-tabbed the user's columns onto whichever display
        // happened to be up first. Ordinary hot-plug takes the same debounce, which
        // is also the fix for the burst of `didChangeScreenParameters` a wake emits.
        //
        // A change with the *same* set of displays does not: resolution, Dock size
        // and menu-bar changes all arrive here too, no window crosses a display
        // because of one, and pausing for three seconds with the tab bars hidden
        // would be a visible cost for nothing. Any of them arriving while already
        // paused still extends the wait, so a display that comes back at a
        // different resolution is covered.
        let attached = Set(displays.displays.map(\.uuid))
        let setChanged = attached != knownDisplayUUIDs
        knownDisplayUUIDs = attached
        guard setChanged || gate.isSuspended else {
            // Window ids survive a geometry change but their frames do not, so the
            // membership stays and only geometry is recomputed.
            windows.refresh()
            refresh(reason: "display geometry changed")
            return
        }
        gate.suspend(reason: "displays changing")
    }

    /// Forget the per-display state of displays that are no longer attached.
    ///
    /// `stacks` and `restoredSpaces` are deliberately kept: membership is the memory
    /// that puts a replugged display's windows back, and re-seeding it from disk
    /// must not overwrite live state. What has to go is everything geometric. A
    /// surviving `layouts[key]` makes `managedStacks` report a vanished space as
    /// managed, so a keyboard action silently acts on it; a surviving verify timer
    /// runs `placement.verifyPending` against a layout for a display that no longer
    /// exists.
    private func pruneStateForDepartedDisplays() {
        let attached = Set(displays.displays.map(\.uuid))
        for key in Array(layouts.keys) where !attached.contains(key.displayUUID) {
            layouts.removeValue(forKey: key)
        }
        frameVerification.cancel { !attached.contains($0.displayUUID) }
        model.forgetFocus(onDisplaysOtherThan: attached)
    }

    // MARK: - Sleep, lock and display settling

    var isSuspended: Bool { gate.isSuspended }
    /// What the status item and its menu say while paused. Nil when running.
    var suspensionSummary: String? { gate.summary }
    var shouldShowRestorePrompt: Bool { gate.shouldShowPrompt }
    /// For Diagnostics: which readiness condition is currently failing.
    var restoreBlocker: String? { gate.blocker }
    /// For Diagnostics: what the last re-home pass did.
    var lastRehomeSummary: String { rehomeSummary }
    /// For Diagnostics: how much of the post-resume grace period is left, if any.
    var restoreGraceRemaining: TimeInterval? { gate.graceRemaining }

    func restoreNow() { gate.restoreNow() }

    /// A pause began. No framing, no membership change, no raising, no persisting —
    /// the membership itself is left exactly as it was, because it is the thing being
    /// protected, and it is what makes an unlock look like nothing happened.
    private func didSuspend() {
        // Their geometry is about to be meaningless, and a tab bar or divider left
        // over a display that is going away is the most visible way to get this
        // wrong.
        furniture.hideAll()
        frameVerification.cancelAll()
        spaceSettle.cancel()
        // Nothing is persisted while paused, so a half-connected desktop can never
        // reach disk — where it would come back on the next launch as if it had
        // been deliberate.
        persistDelay.cancel()
    }

    private func didResume(reason: String) {
        pruneStateForDepartedDisplays()
        // Any claim outstanding when the displays went is meaningless: a claim says
        // where a window was *going*, and where every window is has just been decided
        // for us. Cleared here rather than inside `rehome`, which runs repeatedly
        // during the grace period and must respect a claim a fresh drop has taken.
        model.releaseAllClaims()
        // The inventory is per-space and everything cached predates the sleep, so
        // it describes a desktop that no longer exists.
        windows.refresh()
        // Logged whether or not it changed anything. This is the pass that matters,
        // and its absence from the log after a wake reads as "the re-home never ran".
        rehome(reason: reason)
        appLog(Log.layout, "layout", rehomeSummary)
        // Reuse the existing raise quiet period: the first refresh after a resume
        // must not raise, or it activates apps across every display at once and can
        // carry the user off the space they just unlocked onto.
        lastSpaceChange = Date()
        refresh(reason: "resumed after \(reason)", allowRaise: false)
        onSuspensionChanged?()

        scheduleSpaceSettle(reason: "settled after \(reason)")
    }

    /// Whether macOS is still expected to be moving windows about after a resume.
    private var isRestoringWindows: Bool { gate.isInGracePeriod }

    /// Put every window into the pane nearest where macOS actually left it.
    ///
    /// This is the whole point of the pause. `ColumnStacks.reconcile` decides
    /// membership with no geometry at all: it evicts whatever is no longer on a
    /// space and re-adopts it into the pane with the *fewest windows*. Run against
    /// a half-restored desktop that answers wrongly for nearly every window, it
    /// scrambles the panes and then `placement.apply` physically frames them that
    /// way. Following macOS instead — the display it put each window on, the pane
    /// nearest where it landed — is what makes an unlock look like nothing happened,
    /// and what makes replugging a display repair itself with no attempt to drag
    /// windows back to a display that might return later.
    ///
    /// Safe to run repeatedly, which is what the restore grace period does with it:
    /// a pass where every window is already where it belongs returns the membership
    /// unchanged and logs nothing.
    /// - Parameter reenumerate: false when the caller has just refreshed the display
    ///   and space registries, so a pass inside `performRefresh` does not read them
    ///   twice on every refresh of the grace period.
    @discardableResult
    private func rehome(reason: String, reenumerate: Bool = true) -> Bool {
        if reenumerate {
            displays.refresh()
            spaces.refresh()
        }
        let configuration = store.configuration
        let before = model.stacks

        var targets: [(display: DisplayInfo, key: SpaceKey)] = []
        for display in displays.displays {
            let key = spaces.currentKey(onDisplay: display)
            // A native or fullscreen space is left alone here as everywhere else:
            // windows that landed on one are simply not re-homed.
            guard status(on: display, key: key).isManaged else { continue }
            targets.append((display, key))
        }
        guard !targets.isEmpty else {
            rehomeSummary = "nothing to re-home — no tabbed space is showing"
            return false
        }

        // A space this session has never held in memory — a display replugged with
        // desktops we have not visited — must still take its saved shape and
        // membership from disk first. Creating its stacks below without this would
        // make `refresh` believe it had already been restored and lose the saved
        // layout. It now has to come *before* the geometry too: the target rects are
        // the space's own tree tiled, and that tree is what seeding brings back.
        for target in targets where model[target.key] == nil {
            model.update(target.key, to: seedStacks(
                for: target.key,
                settings: configuration.settings(for: target.key),
                eligible: eligibleWindows(on: target.display, key: target.key)
            ))
        }

        // Pane geometry depends only on the visible frame and the tree — never on
        // membership — so every target rect can be computed before a single
        // membership decision is made.
        var trees: [SpaceKey: PaneNode] = [:]
        var layoutsByKey: [SpaceKey: LayoutResult] = [:]
        for target in targets {
            guard let tree = model[target.key]?.tree else { continue }
            trees[target.key] = tree
            layoutsByKey[target.key] = LayoutEngine.compute(LayoutInput(
                visibleFrame: target.display.visibleFrame,
                tree: tree,
                metrics: configuration.metrics
            ))
        }

        // The same filters `eligibleWindows` uses, resolved straight from geometry —
        // including the hold, or a member blocked by a dialog across a wake is skipped
        // here and then scrambled into the emptiest pane by `reconcile`.
        let known = Set(model.stacks.values.flatMap(\.allWindows))
        var landings: [MembershipRehome.Landing] = []
        for snapshot in windows.allSnapshots
        where isTabEligible(snapshot.windowID) && !floatingTabs.contains(snapshot.windowID) {
            // A floating tab's window stands nowhere near its pane, so its frame says
            // nothing about which one; `reconcile` keeps it on the right display.
            // This re-*homes*; it does not adopt. A window in no pane at all is
            // left to `reconcile`, which is where the user's "adopt new windows"
            // setting is honoured — otherwise turning it off would be undone by
            // every wake.
            guard configuration.adoptNewWindows || known.contains(snapshot.windowID) else { continue }
            // A window the user has explicitly assigned outranks geometry until it
            // gets there — the same rule `eligibleWindows` follows. Without this, a
            // drop across a display boundary during the restore grace period would be
            // undone by the very next pass, because the window is still standing
            // mostly on the display it came from.
            guard model.claims[snapshot.windowID] == nil else { continue }
            guard let display = displays.display(for: snapshot.frame) else { continue }
            let key = spaces.currentKey(onDisplay: display)
            guard let layout = layoutsByKey[key],
                  let pane = LayoutEngine.nearestPaneID(to: snapshot.frame, in: layout) else { continue }
            landings.append(MembershipRehome.Landing(windowID: snapshot.windowID, key: key, pane: pane))
        }

        let result = MembershipRehome.apply(landings: landings, to: model.stacks, trees: trees)
        guard result.stacks != before else {
            // Said explicitly rather than left blank: "nothing needed doing" and "it
            // never ran" must not look the same to whoever is reading the log after
            // a wake went wrong.
            rehomeSummary = "\(landings.count) window(s) already where they belong (\(reason))"
            return false
        }
        model.replaceAll(result.stacks)
        // No claim is taken here, deliberately, unlike `assign`. A drop has to be
        // claimed because the user's intent disagrees with where the window is
        // standing; a landing *is* where the window is standing — resolved with the
        // very same `displays.display(for:)` call `eligibleWindows` uses — so the
        // reconcile that follows already agrees. A claim would be a no-op at best,
        // and at worst pins a window to a space its frame will never confirm.
        for landing in landings where result.moved.contains(landing.windowID) {
            // A size the user chose by hand for a pane on a display that may now
            // be gone cannot apply, and while the mark stands `setFrame` skips the
            // window entirely, so it would never reach its new pane at all.
            placement.clearManualSize(landing.windowID)
            // Named individually, because a count alone cannot answer "why did that
            // window end up over there" — which is the one question this feature
            // gets asked.
            let from = before.first { $0.value.pane(of: landing.windowID) != nil }
            let origin = from.map { entry in
                entry.value.pane(of: landing.windowID)
                    .map { "\(entry.key) \(entry.value.logLabel(of: $0))" } ?? "\(entry.key)"
            } ?? "no pane"
            let arrival = result.stacks[landing.key]
                .map { $0.logLabel(of: landing.pane) } ?? "a pane"
            appLog(Log.layout, "layout", "\(windowLabel(landing.windowID)): \(origin) → \(landing.key) \(arrival)")
        }
        rehomeSummary = "re-homed \(landings.count) window(s), \(result.moved.count) changed space (\(reason))"
        return true
    }

    // MARK: - Tab bars

    private func makeTabPanel(for displayUUID: String) -> TabBarPanel {
        let panel = TabBarPanel(displayUUID: displayUUID)
        panel.onSelectTab = { [weak self] windowID in self?.activateTab(windowID, source: "bar click") }
        // The middle-click preference is checked *here*, at the gesture it is named
        // after, rather than inside `closeTab` — the palette's own `Close tab` row calls
        // the same method and must not be silently dead when the setting is off. Read
        // from the closure on every press, so turning it off takes effect without
        // waiting for a refresh; that is what gating inside `closeTab` was protecting.
        panel.onCloseTab = { [weak self] windowID in
            guard let self, store.configuration.closeTabOnMiddleClick else { return }
            closeTab(windowID)
        }
        panel.onSelectHiddenTab = { [weak self] windowID in self?.activateTab(windowID, source: "overflow menu") }
        panel.onSelectFloatingApp = { [weak self] id in
            self?.raiseFloatingApp(id, onDisplayUUID: displayUUID)
        }
        // Ungated: with its setting off there is no button to press.
        panel.onTabCloseButton = { [weak self] windowID in self?.closeTab(windowID) }
        panel.onTabContextMenu = { [weak self] windowID in
            self?.onTabContextMenu?(windowID, displayUUID)
        }
        panel.onTabDragMoved = { [weak self] windowID, point in self?.drags.tabDragMoved(windowID, to: point) }
        panel.onTabDragEnded = { [weak self] windowID, point in self?.drags.tabDragEnded(windowID, at: point) }
        panel.onTabDragCancelled = { [weak self] windowID in self?.drags.tabDragCancelled(windowID) }
        panel.onSelectPane = { [weak self] paneID in
            self?.focusPane(paneID, onDisplayUUID: displayUUID)
        }
        // Every header action resolves its space from the display this panel belongs
        // to, like the pane selection above — never from the pointer or the active
        // display. The pane id then makes the target unambiguous.
        panel.onRefitPane = { [weak self] paneID in
            guard let self, let key = key(forDisplayUUID: displayUUID) else { return }
            refitPane(paneID, key: key)
        }
        panel.onAddColumn = { [weak self] paneID in
            guard let self, let key = key(forDisplayUUID: displayUUID) else { return }
            insertPane(after: paneID, axis: .horizontal, key: key)
        }
        // "Split horizontally" puts a new pane *below* this one, which is a
        // `.vertical` split — see `PaneAxis` for the naming trap.
        panel.onSplitPane = { [weak self] paneID in
            guard let self, let key = key(forDisplayUUID: displayUUID) else { return }
            insertPane(after: paneID, axis: .vertical, key: key)
        }
        panel.onClosePane = { [weak self] paneID in
            guard let self, let key = key(forDisplayUUID: displayUUID) else { return }
            closePane(paneID, key: key)
        }
        return panel
    }

    // MARK: - Pane dividers

    private func makeDividerPanel(for displayUUID: String) -> ColumnDividerPanel {
        let panel = ColumnDividerPanel(displayUUID: displayUUID)
        panel.onCommit = { [weak self] divider, position in
            self?.commitDividerDrag(divider, to: position, onDisplayUUID: displayUUID)
        }
        return panel
    }

    /// The divider was released. Only now is anything reframed: several apps need
    /// more than one 0.35 s staged pass to accept a frame, so they cannot possibly
    /// follow a pointer, and trying would leave half of them mid-sequence.
    ///
    /// The divider carries its own node's box and fractions, so this works the same
    /// for a nested row boundary as for a top-level column one — and neither has to
    /// re-derive the tiling arithmetic.
    private func commitDividerDrag(
        _ divider: LayoutResult.Divider,
        to position: CGFloat,
        onDisplayUUID displayUUID: String
    ) {
        guard let display = displays.display(uuid: displayUUID) else { return }
        let key = spaces.currentKey(onDisplay: display)
        guard var paneStacks = model[key] else { return }
        let updated = LayoutEngine.fractions(
            divider.fractions,
            afterDraggingDivider: divider.index,
            to: position,
            axis: divider.axis,
            in: divider.nodeRect,
            metrics: store.configuration.metrics
        )
        guard updated != divider.fractions else { return }
        var tree = paneStacks.tree
        guard tree.setFractions(updated, at: divider.path) else { return }
        // `resize` refuses anything but a fractions change, which is all this is —
        // and is the guard against a stale divider path landing on a node the tree no
        // longer has the same shape at.
        guard paneStacks.resize(to: tree) else { return }
        model.update(key, to: paneStacks)
        schedulePersist()
        // No need to clear `settledFrames`: the target rect has changed, so the
        // "already where this app settled for this same target" check in
        // `Placement.setFrame` falls through of its own accord.
        refresh(reason: "pane sizes changed")
    }

    // MARK: - Refit

    /// Put a pane's windows back on the pane frame, undoing any hand resizing.
    func refitPane(_ paneID: PaneID, key: SpaceKey) {
        guard let paneStacks = model[key] else { return }
        refit(paneStacks.windows(inPane: paneID), reason: "\(paneStacks.logLabel(of: paneID)) refitted")
    }

    func refitAllPanes(for key: SpaceKey) {
        guard let paneStacks = model[key] else { return }
        refit(paneStacks.allWindows, reason: "all windows refitted")
    }

    private func refit(_ windowIDs: [WindowID], reason: String) {
        for windowID in windowIDs {
            placement.clearManualSize(windowID)
            // Restart the strategy ladder rather than trusting an earlier "this is
            // the best it will do" — that is what asking for a refit means.
            placement.forget(windowID)
        }
        refresh(reason: reason)
    }

    /// Back to even shares at **every** level, not just the root — with rows in the
    /// picture, "reset" has to reach a nested split too or the menu item would
    /// silently do half its job.
    func resetPaneSizes(for key: SpaceKey) {
        guard var paneStacks = model[key] else { return }
        let even = paneStacks.tree.withEqualFractions()
        guard even != paneStacks.tree, paneStacks.resize(to: even) else { return }
        model.update(key, to: paneStacks)
        schedulePersist()
        refresh(reason: "pane sizes reset")
    }

    /// Whether the refit actions have anything to do on this space.
    func hasManuallySizedWindows(for key: SpaceKey) -> Bool {
        model[key]?.allWindows.contains { placement.isManuallySized($0) } ?? false
    }

    /// Whether "Reset pane sizes" would change anything — false for a single pane,
    /// and for a tree already at even shares.
    func hasResizedPanes(for key: SpaceKey) -> Bool {
        guard let tree = model[key]?.tree else { return false }
        return tree.withEqualFractions() != tree
    }

    /// How many panes sit side by side at the top level, for the status icon and its
    /// tooltip. Live model first, falling back to what is on disk for a space this
    /// session has not seen yet.
    func topLevelColumnCount(for key: SpaceKey) -> Int {
        model[key]?.tree.topLevelColumnCount ?? store.configuration.settings(for: key).topLevelColumnCount
    }

    /// The panes of a space in reading order, for the per-pane tab submenus.
    func panes(for key: SpaceKey) -> [PaneID] { model[key]?.paneIDs ?? [] }

    /// Where one window sits, for the inspector and the palette.
    ///
    /// Searched across every space, not just the active one: the inspector's window
    /// list is the whole on-screen inventory, which spans displays. A window is in at
    /// most one pane of one space, so the first hit is the only hit and dictionary
    /// order cannot make this ambiguous.
    func paneLocation(of windowID: WindowID) -> PaneLocation? {
        model.location(of: windowID)
    }

    private func key(forDisplayUUID displayUUID: String) -> SpaceKey? {
        displays.display(uuid: displayUUID).map { spaces.currentKey(onDisplay: $0) }
    }

    /// Which pane counts as focused for highlighting purposes.
    ///
    /// Nothing has been clicked yet on a freshly restored layout, so fall back to
    /// whichever pane owns the front-most window. Without this every pane
    /// would render as unfocused until the user interacted, which reads as a bug.
    private func effectiveFocusedPane(for key: SpaceKey) -> PaneID? {
        model.effectiveFocusedPane(for: key, zOrder: windows.zOrder())
    }

    private func refreshTabPanels() {
        for display in displays.displays {
            guard let (key, layout) = managedLayout(on: display) else {
                furniture.hide(on: display.uuid)
                continue
            }
            furniture.show(scene(on: display, key: key, layout: layout))
        }
    }

    /// The placeholders alone, for the end of a drag: two of the drop paths return
    /// without a refresh of any kind, and the panels were hidden when the drag began.
    private func refreshEmptyPanePanels() {
        for display in displays.displays {
            guard let (key, layout) = managedLayout(on: display) else {
                furniture.emptyPanes.hide(on: display.uuid)
                continue
            }
            furniture.showEmptyPanes(scene(on: display, key: key, layout: layout))
        }
    }

    /// What `display`'s furniture should show, from the live model.
    private func scene(on display: DisplayInfo, key: SpaceKey, layout: LayoutResult) -> FurnitureScene {
        FurnitureScene(
            display: display,
            layout: layout,
            stacks: model[key],
            focusedPane: effectiveFocusedPane(for: key),
            metrics: store.configuration.metrics,
            isDragging: drags.isDragging,
            showsTabCloseButtons: store.configuration.showTabCloseButtons,
            floatingTabs: floatingTabs,
            floatingApps: store.configuration.classifier.floatingApps(in: floatingWindows(on: display)),
            windowStack: windowStack()
        )
    }

    /// The subject window's app icon, for the palette's header — from the cache the
    /// headers use.
    func appIcon(for snapshot: WindowSnapshot) -> NSImage? { furniture.icon(for: snapshot) }

    // MARK: - Persistence

    /// Both persistence entry points are gated on the pause, including the one
    /// `stop()` uses at quit: what is on disk is the pre-sleep membership, which is
    /// exactly what should be there, and a half-connected desktop written over it
    /// would come back on the next launch as if it had been chosen.
    private func schedulePersist() {
        guard !gate.isSuspended else { return }
        persistDelay.schedule(after: 1.5) { [weak self] in
            self?.persistMembership()
        }
    }

    func persistMembership() {
        guard !gate.isSuspended else { return }
        let snapshots = windows.snapshotsByID
        store.mutate { configuration in
            for (key, paneStacks) in model.stacks {
                let identities = MembershipRestore.identities(from: paneStacks, snapshots: snapshots)
                configuration.updateSettings(for: key) { $0.record(tree: paneStacks.tree, identities: identities) }
            }
        }
    }

    /// Re-read config from disk and reapply — used after the settings window
    /// changes exclusions or metrics.
    func configurationChanged() {
        refresh(reason: "configuration changed")
    }
}

extension TabController: DragHost {
    func releaseClaim(on windowID: WindowID) { model.releaseClaim(on: windowID) }
    func dragDidEnd() { refreshEmptyPanePanels() }
}
