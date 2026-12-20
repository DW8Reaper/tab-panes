import AppKit

/// Window levels for our own furniture, in one place so the ordering is visible.
///
/// **Desktop furniture sits at `.floating`, not at `.statusBar`.** `.floating` (3) is
/// above every ordinary window but *below* the Dock (20) and the menu bar, which is
/// where a tab bar and a divider belong: they decorate the desktop rather than
/// outranking the system's own chrome.
///
/// **One family is deliberately the exception and sits *below* every ordinary
/// window**: the empty-pane placeholders. Everything else here names or overlays a
/// pane that holds windows, so it has to outrank them to be seen at all. An empty
/// pane holds none, so there is nothing of ours to lose behind — and being behind is
/// what stops a floating dialog or a window mid-drag from wearing an accent tint as
/// it crosses the area. See `emptyPane`.
///
/// The tab bar and the divider share a level, and nothing depends on which of the two
/// ends up in front. Their *clickable* areas are disjoint by construction — a divider
/// panel is exactly its own gap, and `TabBarContentView.hitTest` declines everything
/// outside a pane's header, so a click in the break between two headers falls through
/// to the divider whatever the z-order says. The one place the frames genuinely
/// overlap is a divider mid-drag, when it grows to the whole usable area; it is
/// transparent there and already owns the mouse.
///
/// **Two windows here are not panels and not furniture** — the action palette and the
/// first-run setup window. Both outrank the tab bars, for the same reason in two
/// flavours: they exist because the user asked for them, and ours covering them would
/// read as the app being broken. See `onboarding` for why it takes a level of its own
/// rather than joining the furniture at `.floating`.
///
/// **The action palette is not desktop furniture**, which is why it is the one panel
/// above the drop zones. It is up only for as long as the user is choosing from it, it
/// was asked for by keystroke, and a window that covered it would make the keystroke
/// look dead. It is still below the restore prompt — see `actionPalette`.
///
/// The drop-zone overlay is deliberately **above** both, so the zones read clearly
/// over the headers during a drag. That is why `DropZoneOverlay` trims the tab bar's
/// height off each zone rect — with the zone on top, the alternative is a zone drawn
/// across the very header it is naming.
///
/// **The absolute level is not what keeps a panel out of Mission Control.** These
/// were briefly lowered below `kCGDockWindowLevel` (20) on the theory that
/// outranking the Dock was why the tab bars drew over Mission Control's
/// desktop-preview strip. It made no difference, because the deciding factor is
/// `collectionBehavior`, not the level: AppKit defines
/// `NSWindowCollectionBehaviorStationary` as "unaffected by exposé, stays visible
/// and stationary, like desktop window" — an explicit opt-out — against
/// `NSWindowCollectionBehaviorTransient`, "floats in spaces, hidden by exposé".
/// The panels use `.transient`. Don't reach for the level to solve an Exposé
/// problem.
enum PanelLevel {
    /// Headers and dividers are at the **normal** level, each ordered directly above
    /// the front window of its own pane(s) — see `FurnitureOrder` in `TabPanesCore` for why
    /// neither `.floating` nor below-normal works. A dialog in front of a pane then draws
    /// over its furniture like any window would.
    static let tabBar = NSWindow.Level.normal
    static let divider = NSWindow.Level.normal
    /// For the length of a divider drag only. The panel grows to the whole tiled area
    /// to draw its preview line, which must cross the panes' windows to be seen.
    static let dividerDrag = NSWindow.Level.floating
    static let dropZone = NSWindow.Level.statusBar
    /// Below every ordinary window, deliberately. An empty pane has no managed windows
    /// in it, so nothing of ours is lost by being behind — and a floating dialog or a
    /// window mid-drag that crosses the pane then draws over the placeholder rather
    /// than wearing an accent tint. Well above the desktop and its icons, so it still
    /// paints on the wallpaper.
    static let emptyPane = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
    /// The header buttons' tooltip. Above the furniture, because it is summoned by
    /// hovering a tab bar and describes a button on it — drawn *under* that bar it would
    /// be invisible in the one place it is needed. A step above the onboarding window
    /// rather than level with it: the two cannot meaningfully collide (a header covered by
    /// the setup window cannot be hovered), but a tie is decided by whichever was ordered
    /// front last, and there is no reason to leave that to chance.
    static let headerTooltip = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
    /// The first-run setup window: **one step above the furniture, not level with it.**
    ///
    /// It carries the one instruction the app cannot work without, so nothing of ours
    /// may cover it. A bare `.floating` would tie with `tabBar` and `divider`, and a tie
    /// is decided by whichever was ordered front last — which is a refresh away, since
    /// `Furniture.show` calls `orderFront` on every pass. That is invisible during the
    /// first run, when there is no permission and so no furniture at all, and it bites
    /// the *other* way in: onboarding is also reachable from the status menu long after
    /// the app is managing windows.
    ///
    /// Deliberately still below the drop zones, the palette and the restore prompt.
    /// Those are all momentary and asked for; this is a window left open, and it has no
    /// business outranking a drag in progress or the way out of a paused state.
    static let onboarding = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
    /// Above the drop zones, below the restore prompt. The user summoned it with a
    /// keystroke, so nothing ordinary may cover it — but the way out of a stuck state
    /// still outranks it, which is the ordering the paused case depends on.
    static let actionPalette = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    /// The copy of a tab that follows the pointer while it is dragged. Above the drop
    /// zones, because it rides over the very pane bodies they light up; shares the
    /// palette's level because the two never coexist — pressing a tab is a click outside
    /// the palette, which dismisses it.
    static let tabDragGhost = actionPalette
    /// Above the tab bars: it only ever appears while everything else is hidden,
    /// but if one of ours did linger, the way out of a stuck state must not be the
    /// thing that ends up behind it.
    static let restorePrompt = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
}
