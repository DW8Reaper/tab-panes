import AppKit
import TabPanesCore

struct TabItem: Equatable {
    let windowID: WindowID
    let title: String
    let appName: String
    let icon: NSImage?
    let isActive: Bool
    /// The window floats: choosing the tab raises it, and it will not fill the pane.
    let isFloating: Bool

    var displayTitle: String { WindowNaming.shortTitle(title: title, appName: appName) }

    static func == (lhs: TabItem, rhs: TabItem) -> Bool {
        lhs.windowID == rhs.windowID
            && lhs.title == rhs.title
            && lhs.appName == rhs.appName
            && lhs.isActive == rhs.isActive
            && lhs.isFloating == rhs.isFloating
    }
}

struct FloatingAppItem: Equatable {
    let app: FloatingApp
    let icon: NSImage?

    static func == (lhs: FloatingAppItem, rhs: FloatingAppItem) -> Bool { lhs.app == rhs.app }
}

struct TabPaneModel: Equatable {
    let paneID: PaneID
    /// Where this pane's strip lives, in AX coordinates.
    let tabBarRect: CGRect
    let tabs: [TabItem]
    let isFocused: Bool
    /// At least one window in this pane has been resized by hand. The refit button is
    /// drawn either way now; this **lights** it, which is what keeps it the one thing on
    /// screen that says a manual size is in effect — there is nothing else that does.
    let needsRefit: Bool
    /// False for the only pane, where the model forbids closing. The button is still
    /// drawn there, **disabled** — see `HeaderButtonKind.close`.
    let canClose: Bool
    /// Every tab carries a close button (`Configuration.showTabCloseButtons`).
    let showsTabCloseButtons: Bool
    /// `LayoutMetrics.effectiveMinimumTabWidth`.
    let minimumTabWidth: CGFloat
    /// The apps with a floating window on this desktop, for the button that brings one back.
    /// The same list in every header: they belong to the desktop, not to a pane.
    let floatingApps: [FloatingAppItem]
}

/// The buttons on the right of every pane header, in fixed left-to-right slots.
///
/// All of them are **always drawn**. The slots were reserved whether or not each held a
/// button, so that a button coming and going could never reflow the tabs; with every
/// slot now filled, that reservation only has to keep the group's footprint fixed.
enum HeaderButtonKind: String, CaseIterable {
    /// A menu of the apps with a window that has no tab, to bring one to the front.
    /// **Disabled when there are none**, like `close`. First, so that adding it moved no other button.
    case floating
    /// **Always drawn.** It used to appear only when `needsRefit`, which left a hole in
    /// the middle of the group whenever nothing had been hand-resized — and refitting a
    /// pane that is already fitted costs nothing, so there was no case to protect. What
    /// `needsRefit` still decides is the glyph's *colour*: see `symbols`.
    case refit
    /// A new empty pane immediately to the right of this one.
    case addColumn
    /// A new empty pane immediately below this one, splitting only this pane's box.
    case splitHorizontal
    /// Remove this pane; its tabs go to the neighbour. **Disabled, not omitted**, on the
    /// only pane: hiding it left the group with a visibly empty trailing slot, which reads
    /// as a button that failed to draw rather than as one that does not apply. Closing the
    /// only pane is forbidden by the model, so a disabled control is the honest state —
    /// and unlike an absence it can say *why*, in `disabledReason`.
    case close

    /// Left to right. Stable across every state, which is what the reservation buys.
    var slot: Int {
        switch self {
        case .floating: return 0
        case .refit: return 1
        case .addColumn: return 2
        case .splitHorizontal: return 3
        case .close: return 4
        }
    }

    var symbolName: String {
        switch self {
        case .floating: return "macwindow.on.rectangle"
        case .refit: return "arrow.down.right.and.arrow.up.left"
        case .addColumn: return "rectangle.split.2x1"
        case .splitHorizontal: return "rectangle.split.1x2"
        case .close: return "xmark"
        }
    }

    /// Each says **where the result goes**, not just what the verb is. "Split
    /// horizontally" alone is the trap `PaneAxis` documents — it puts a new pane *below*,
    /// which is a `.vertical` split, and it catches everyone. A tooltip is the one place
    /// that can be answered before the click rather than after it.
    var tooltip: String {
        switch self {
        case .floating: return "Floating apps — bring one to the front"
        case .refit: return "Refit windows to pane"
        case .addColumn: return "Add a column to the right"
        case .splitHorizontal: return "Split horizontally — new pane below"
        case .close: return "Close this pane, its tabs go to the neighbour"
        }
    }

    /// Why this button is dim, for the one state where it can be. A disabled control with
    /// no explanation is the thing a greyed-out button is usually blamed for, and the
    /// tooltip is the only place here that can answer it — the same reason the palette
    /// names *why* a desktop row is dead rather than just dimming it. It reuses the
    /// enabled label's own words: there is no neighbour, so there is nothing to close into.
    var disabledReason: String {
        switch self {
        case .floating: return "Every window on this desktop has a tab"
        case .close: return "The only pane — there is no neighbour for its tabs"
        case .refit, .addColumn, .splitHorizontal: return tooltip
        }
    }
}

/// One borderless panel per **band** of pane headers — every pane whose strip sits
/// at the same height, which for a flat row of columns is all of them.
///
/// It used to be one panel per display, which was the same thing until panes could
/// be stacked into rows. With rows the union of every header runs from the top
/// row's strip down to the bottom row's, i.e. across most of the display, and a
/// panel that large would sit above every window at `PanelLevel.tabBar` — relying
/// on clicks in its transparent middle reaching the window underneath. That is
/// precisely the bet `ColumnDividerPanel` refuses to make, for the same reason.
/// A panel per band is never more than a strip tall, so it can only ever intercept
/// clicks where a header actually is.
///
/// `.canJoinAllSpaces` means one panel serves every Space on the display; its
/// contents are re-rendered when the active Space changes. That avoids needing a
/// private API to assign windows to Spaces, at the cost of having to explicitly
/// hide it when the current Space is native or fullscreen.
///
/// `.nonactivatingPanel` is essential: clicking a tab must raise the target
/// window, not steal focus into this app.
final class TabBarPanel: OverlayPanel {
    let displayUUID: String

    var onSelectTab: ((WindowID) -> Void)? {
        get { contentStrip.onSelectTab }
        set { contentStrip.onSelectTab = newValue }
    }

    var onSelectPane: ((PaneID) -> Void)? {
        get { contentStrip.onSelectPane }
        set { contentStrip.onSelectPane = newValue }
    }

    var onRefitPane: ((PaneID) -> Void)? {
        get { contentStrip.onRefitPane }
        set { contentStrip.onRefitPane = newValue }
    }

    var onAddColumn: ((PaneID) -> Void)? {
        get { contentStrip.onAddColumn }
        set { contentStrip.onAddColumn = newValue }
    }

    var onSplitPane: ((PaneID) -> Void)? {
        get { contentStrip.onSplitPane }
        set { contentStrip.onSplitPane = newValue }
    }

    var onClosePane: ((PaneID) -> Void)? {
        get { contentStrip.onClosePane }
        set { contentStrip.onClosePane = newValue }
    }

    /// A tab chosen from the overflow menu rather than clicked in the strip.
    var onSelectHiddenTab: ((WindowID) -> Void)? {
        get { contentStrip.onSelectHiddenTab }
        set { contentStrip.onSelectHiddenTab = newValue }
    }

    /// An app chosen from the floating-apps menu, by `FloatingApp.id`.
    var onSelectFloatingApp: ((String) -> Void)? {
        get { contentStrip.onSelectFloatingApp }
        set { contentStrip.onSelectFloatingApp = newValue }
    }

    /// A tab's own close button — separate from `onCloseTab`, the middle-click, because
    /// each has its own setting.
    var onTabCloseButton: ((WindowID) -> Void)? {
        get { contentStrip.onTabCloseButton }
        set { contentStrip.onTabCloseButton = newValue }
    }

    var onCloseTab: ((WindowID) -> Void)? {
        get { contentStrip.onCloseTab }
        set { contentStrip.onCloseTab = newValue }
    }

    var onTabContextMenu: ((WindowID) -> Void)? {
        get { contentStrip.onTabContextMenu }
        set { contentStrip.onTabContextMenu = newValue }
    }

    /// A tab is being dragged: the window, and the pointer in AX coordinates.
    var onTabDragMoved: ((WindowID, CGPoint) -> Void)? {
        get { contentStrip.onTabDragMoved }
        set { contentStrip.onTabDragMoved = newValue }
    }

    var onTabDragEnded: ((WindowID, CGPoint) -> Void)? {
        get { contentStrip.onTabDragEnded }
        set { contentStrip.onTabDragEnded = newValue }
    }

    var onTabDragCancelled: ((WindowID) -> Void)? {
        get { contentStrip.onTabDragCancelled }
        set { contentStrip.onTabDragCancelled = newValue }
    }

    /// The pane and tab slot of *this* panel's headers under an AX point, if any.
    func tabDropSlot(atAX point: CGPoint) -> (paneID: PaneID, slot: Int)? {
        contentStrip.dropSlot(atAX: point)
    }

    /// What a tab drag in progress looks like here: the dragged tab dimmed wherever it
    /// is drawn, and an insertion bar where it would land. Nil clears either.
    func showTabDrag(dragging windowID: WindowID?, indicator: (paneID: PaneID, slot: Int)?) {
        contentStrip.showTabDrag(dragging: windowID, indicator: indicator)
    }

    private let contentStrip = TabBarContentView()
    private let backgroundContainer = PassthroughView()
    private var paneBackgrounds: [NSVisualEffectView] = []
    private var lastPanes: [TabPaneModel] = []
    private var lastContentSize: CGSize = .zero

    init(displayUUID: String) {
        self.displayUUID = displayUUID
        // `.floating`: above every ordinary window, below the Dock and the menu bar.
        // Shared with the divider panels — see `PanelLevel` for why that is safe.
        super.init(level: PanelLevel.tabBar, hasShadow: false)

        // The panel spans every pane, but its background must not: one
        // continuous bar across the gaps makes two panes read as a single
        // header. So the root is transparent and each pane gets its own vibrant
        // background, leaving a real see-through break between them.
        let root = PassthroughView()
        root.autoresizingMask = [.width, .height]
        backgroundContainer.autoresizingMask = [.width, .height]
        root.addSubview(backgroundContainer)
        contentStrip.autoresizingMask = [.width, .height]
        // Tabs are drawn above the backgrounds, so the strip is a sibling rather
        // than a child — a view's subviews always draw over its own content.
        root.addSubview(contentStrip)
        contentView = root
    }

    /// Keeps one rounded vibrant backing view per pane, sized to the strips the
    /// content view laid out.
    private func syncPaneBackgrounds(to rects: [CGRect]) {
        while paneBackgrounds.count < rects.count {
            let view = NSVisualEffectView().styledAsBackdrop(.titlebar, cornerRadius: 7)
            // A little of the real desktop through the frosted plate. Deliberately on
            // this background view and not on the panel: `contentStrip` is a sibling,
            // so the tabs, glyphs and separator stay fully opaque and legible while
            // only the plate behind them thins out. Set here rather than in the
            // per-frame loop below — it never varies.
            view.alphaValue = 0.8
            backgroundContainer.addSubview(view)
            paneBackgrounds.append(view)
        }
        while paneBackgrounds.count > rects.count {
            paneBackgrounds.removeLast().removeFromSuperview()
        }
        for (view, rect) in zip(paneBackgrounds, rects) {
            view.frame = rect
            view.isHidden = rect.width <= 0 || rect.height <= 0
        }
    }

    /// - Parameter anchor: the window to sit directly above; see `FurnitureOrder`.
    func update(panes: [TabPaneModel], above anchor: WindowID?) {
        guard !panes.isEmpty, let union = panes.map(\.tabBarRect).unionRect() else {
            orderOut(nil)
            return
        }
        let appKitFrame = DisplayGeometry.appKitRect(fromAX: union)
        if !frame.isApproximatelyEqual(to: appKitFrame, tolerance: 0.5) {
            setFrame(appKitFrame, display: false)
        }
        contentStrip.frame = CGRect(origin: .zero, size: appKitFrame.size)
        // Tab rects are computed against the view's size, so a resize has to
        // re-lay them out even when the tabs themselves are unchanged (e.g. the
        // Dock appearing, or a resolution change).
        if panes != lastPanes || appKitFrame.size != lastContentSize {
            lastPanes = panes
            lastContentSize = appKitFrame.size
            contentStrip.apply(panes: panes, originAX: union.origin)
            syncPaneBackgrounds(to: contentStrip.paneBackgroundRects)
        }
        restack(above: anchor)
    }

    func hidePanel() {
        lastPanes = []
        lastContentSize = .zero
        // A tooltip outlives its own panel otherwise: switching to a native space or into
        // fullscreen hides the headers without the pointer moving, and a label naming a
        // button that is no longer on screen would be left floating over the desktop.
        HeaderTooltipPanel.shared.cancel()
        // A hidden panel may never receive the mouse-up that ends a drag it started,
        // and the ghost would then hang over the desktop.
        contentStrip.cancelTabDrag()
        contentStrip.headerWasHidden()
        orderOut(nil)
    }
}

/// A container that is invisible to the mouse unless one of its subviews wants
/// the click.
///
/// The panel spans the breaks between pane headers, and a click landing in a
/// break belongs to whatever window is underneath — not to us.
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// Draws every pane's tabs and header buttons. One view for the whole row keeps
/// the panel count at one per display rather than one per pane.
final class TabBarContentView: NSView, NSViewToolTipOwner {
    var onSelectTab: ((WindowID) -> Void)?
    var onSelectPane: ((PaneID) -> Void)?
    var onRefitPane: ((PaneID) -> Void)?
    var onAddColumn: ((PaneID) -> Void)?
    var onSplitPane: ((PaneID) -> Void)?
    var onClosePane: ((PaneID) -> Void)?
    var onCloseTab: ((WindowID) -> Void)?
    var onSelectHiddenTab: ((WindowID) -> Void)?
    var onSelectFloatingApp: ((String) -> Void)?
    var onTabCloseButton: ((WindowID) -> Void)?
    var onTabContextMenu: ((WindowID) -> Void)?
    var onTabDragMoved: ((WindowID, CGPoint) -> Void)?
    var onTabDragEnded: ((WindowID, CGPoint) -> Void)?
    var onTabDragCancelled: ((WindowID) -> Void)?

    private struct Placement {
        let rect: CGRect
        let tab: TabItem
        let paneID: PaneID
        /// Whether this tab's pane is the focused one. Every pane shows which
        /// of its windows is active; only the focused pane shows it at full
        /// strength, so "which window is in front here" and "where am I typing"
        /// stay separately readable.
        let isPaneFocused: Bool
        /// The tab's close button, or nil with the setting off.
        let closeRect: CGRect?
    }

    /// A button standing in for the tabs hidden past one end of a pane's strip.
    private struct Overflow {
        struct ID: Equatable {
            let paneID: PaneID
            let isLeading: Bool
        }

        let id: ID
        let rect: CGRect
        /// In tab order.
        let hidden: [TabItem]
        /// The slot a tab dropped on it takes: the pane's own start or end.
        let slot: Int
    }

    private struct HeaderButton {
        let paneID: PaneID
        let kind: HeaderButtonKind
        /// This button has something to do right now: `refit` when a window in the pane has
        /// been hand-resized, `floating` when there are windows with no tab. It is drawn
        /// on a dark accent chip then.
        ///
        /// This is what the button's *visibility* used to carry. Now that it is always
        /// drawn, the colour is the only thing left on screen saying a manual size is in
        /// effect, and that is worth keeping: a window resized larger than its pane peeks
        /// out from behind its tab-mates, and a user who does not know why needs to be
        /// able to find the repair.
        let isPending: Bool
        /// Drawn beside the glyph unless zero — only `floating` has one.
        let count: Int
        let rect: CGRect
        /// The hover chip, **clamped to the group's plate**. Derived at layout time
        /// rather than as a fixed inset of `rect` at draw time: `tabBarHeight` is a user
        /// setting, and on a short header a chip grown by a constant would stand proud of
        /// the plate it is supposed to sit in. The same rule the divider band already
        /// follows — anything drawn inside a band comes from the band's own size.
        let hoverRect: CGRect
        /// Whether pressing it does anything. Only `close` is ever false, on the only
        /// pane. It is still drawn — dimmed, with no hover chip, and swallowing its own
        /// click rather than letting it fall through to the header underneath, which would
        /// otherwise raise a window in answer to pressing a disabled control.
        let isEnabled: Bool
    }

    private var placements: [Placement] = []
    private var paneRects: [(paneID: PaneID, rect: CGRect, isFocused: Bool)] = []
    private var headerButtons: [HeaderButton] = []
    /// The plate behind each pane's button group — every slot, not the gap before
    /// them. One per pane that actually got buttons, so a pane too narrow for them shows
    /// no orphan plate.
    private var paneButtonPlates: [CGRect] = []
    private var overflows: [Overflow] = []
    /// Index of the first drawn tab, per pane, wherever a strip is scrolled. Kept across
    /// `apply`, because a strip only moves as far as its active tab needs (`TabStrip`) —
    /// and across spaces, since one panel serves them all.
    private var stripStarts: [PaneID: Int] = [:]
    private var floatingApps: [FloatingAppItem] = []
    private weak var openMenu: NSMenu?
    private var hoveredWindowID: WindowID?
    /// Index into `headerButtons`, which is rebuilt on every `apply`.
    private var hoveredButton: Int?
    /// The tab a middle-press landed on, if any. See `otherMouseDown`.
    private var pendingCloseWindowID: WindowID?
    /// The tab whose close button a left press landed on. Commits on release over the
    /// same button, for the reason a middle-click does: it can destroy unsaved work.
    private var pressedCloseWindowID: WindowID?
    /// The tab whose close button is under the pointer.
    private var hoveredCloseWindowID: WindowID?
    private var hoveredOverflow: Overflow.ID?

    /// The tab a left press landed on, and where — a drag in waiting until the pointer
    /// has travelled `tabDragThreshold`.
    private var pressedTab: (windowID: WindowID, at: CGPoint)?
    /// Set once that press has become a drag; it then reports until mouse-up.
    private var isDraggingTab = false
    /// Far enough that a slightly shaky click still selects rather than drags.
    private let tabDragThreshold: CGFloat = 5
    /// Drawn state of a drag in progress, which may have started in another panel —
    /// the controller sets these on every panel, so a drop target on another band or
    /// display shows its bar too.
    private var draggedWindowID: WindowID?
    private var dropIndicator: (paneID: PaneID, slot: Int)?
    /// The AX origin `apply` laid out against, for turning a screen point back into
    /// this view's coordinates.
    private var originAX: CGPoint = .zero
    /// Every tab a pane holds, drawn or not — a pane can hold more than fit.
    private var paneTabCounts: [PaneID: Int] = [:]

    /// Where each pane's header background belongs, in this view's coordinates.
    /// The panel turns these into separate vibrant views so the gaps between
    /// panes are genuinely see-through.
    private(set) var paneBackgroundRects: [CGRect] = []

    /// Space above and below a tab, inside its header. The tab fills the rest, so it
    /// follows `tabBarHeight` — it was a fixed 22 pt, and raising the setting grew the
    /// strip around tabs that stayed put, which read as a drawing fault. 3 pt is the
    /// button plate's inset too, so tabs and plate stay one height at every setting,
    /// and the default 26 pt header gives a 20 pt tab.
    private let tabVerticalInset: CGFloat = 3
    private let maximumTabWidth = LayoutMetrics.tabWidthRange.upperBound
    private let closeButtonSide: CGFloat = 14
    /// `»` and two digits. Fixed, so the tabs do not reflow as the count gains a digit.
    private let overflowButtonWidth: CGFloat = 34
    private let tabSpacing: CGFloat = 4
    private let paneInset: CGFloat = 6
    /// Smallest visible break between two pane headers. If the layout's gap
    /// is tighter than this — the gap is user-configurable and can be zero —
    /// the headers are narrowed slightly so a break always shows.
    ///
    /// The divider's own minimum, so at the smallest gap the headers' edges line up
    /// with the windows' below them. It was 8, which at a 6 pt gap shaved a point off
    /// each header and left them visibly narrower than their panes.
    private let minimumPaneBreak: CGFloat = LayoutEngine.minimumDividerGap
    /// One button slot. One per `HeaderButtonKind` is reserved on the right of every header,
    /// always, whether or not each holds a button.
    ///
    /// 22, up from 20: the glyph stays 16 and the breathing room between two of them goes
    /// from 4 pt to 6, which is the padding change and nothing else. That is why the
    /// glyph's inset is its own constant below rather than being folded into this one —
    /// widening the slot would otherwise grow the glyph and leave the gap where it was.
    private let buttonSlotWidth: CGFloat = 22
    /// Inset from a slot's edge to its glyph, per side. Half the gap between two
    /// neighbouring glyphs.
    private let buttonGlyphInset: CGFloat = 3
    /// Reserved padding between the last tab and the button plate, on the same terms as
    /// the slots — the tabs must not reflow around it either. It held a hairline until
    /// the plate arrived; the plate's own edge separates the two now, so what is left is
    /// the gap that keeps a tab from touching it.
    private let buttonGroupGap: CGFloat = 9

    private var reservedButtonWidth: CGFloat {
        HeaderButtonKind.allCases.map(slotWidth).reduce(0, +) + buttonGroupGap
    }

    /// `floating` has room for its count **whether or not it shows one**: the tabs must
    /// not reflow as windows open and close.
    private func slotWidth(_ kind: HeaderButtonKind) -> CGFloat {
        kind == .floating ? buttonSlotWidth + 14 : buttonSlotWidth
    }

    override var isFlipped: Bool { false }

    func apply(panes: [TabPaneModel], originAX: CGPoint) {
        placements = []
        paneRects = []
        headerButtons = []
        paneButtonPlates = []
        paneBackgroundRects = []
        overflows = []
        // Every pane carries the same list; see `TabPaneModel.floatingApps`.
        floatingApps = panes.first?.floatingApps ?? []
        self.originAX = originAX
        paneTabCounts = Dictionary(panes.map { ($0.paneID, $0.tabs.count) }, uniquingKeysWith: { a, _ in a })

        // How much space the layout already leaves between headers. If that is
        // less than the minimum break, take the difference off each header.
        let naturalGap = zip(panes, panes.dropFirst())
            .map { $1.tabBarRect.minX - $0.tabBarRect.maxX }
            .filter { $0 >= 0 }
            .min() ?? .greatestFiniteMagnitude
        let trim = panes.count > 1 ? max(0, (minimumPaneBreak - naturalGap) / 2) : 0

        for pane in panes {
            // Convert the pane's AX strip into this view's coordinates. The
            // panel's own origin is the union's origin, and y is flipped once
            // more because AppKit views are bottom-up.
            let localX = pane.tabBarRect.minX - originAX.x
            let localY = bounds.height - (pane.tabBarRect.maxY - originAX.y)
            let full = CGRect(
                x: localX,
                y: localY,
                width: pane.tabBarRect.width,
                height: pane.tabBarRect.height
            )
            let rect = full.insetBy(dx: min(trim, full.width / 2), dy: 0)
            paneRects.append((pane.paneID, rect, pane.isFocused))
            paneBackgroundRects.append(rect)

            layOutHeaderButtons(for: pane, in: rect)

            // The reserved slots are taken out of the tab row unconditionally, so a
            // button appearing never reflows the tabs — the whole point of reserving
            // them. A pane too narrow to fit both simply shows no tabs: the buttons
            // are the more useful thing there, `close` above all.
            let limit = rect.maxX - paneInset - reservedButtonWidth
            let available = limit - (rect.minX + paneInset)
            guard !pane.tabs.isEmpty, available > 0 else { continue }
            let strip = TabStrip(
                count: pane.tabs.count,
                active: pane.tabs.firstIndex(where: \.isActive),
                available: available,
                previousStart: stripStarts[pane.paneID] ?? 0,
                metrics: TabStrip.Metrics(
                    minimumTabWidth: pane.minimumTabWidth,
                    maximumTabWidth: maximumTabWidth,
                    spacing: tabSpacing,
                    overflowWidth: overflowButtonWidth
                )
            )
            stripStarts[pane.paneID] = strip.visible.lowerBound
            var x = rect.minX + paneInset
            let tabHeight = max(0, rect.height - 2 * tabVerticalInset)
            let y = rect.minY + tabVerticalInset
            if strip.hiddenBefore > 0, strip.hasRoomForButtons {
                overflows.append(Overflow(
                    id: .init(paneID: pane.paneID, isLeading: true),
                    rect: CGRect(x: x, y: y, width: overflowButtonWidth, height: tabHeight),
                    hidden: Array(pane.tabs[..<strip.visible.lowerBound]),
                    slot: 0
                ))
                x += overflowButtonWidth + tabSpacing
            }
            for tab in pane.tabs[strip.visible] {
                let tabRect = CGRect(x: x, y: y, width: strip.tabWidth, height: tabHeight)
                placements.append(Placement(
                    rect: tabRect,
                    tab: tab,
                    paneID: pane.paneID,
                    isPaneFocused: pane.isFocused,
                    closeRect: pane.showsTabCloseButtons ? closeRect(in: tabRect) : nil
                ))
                x += strip.tabWidth + tabSpacing
            }
            if strip.hiddenAfter > 0, strip.hasRoomForButtons {
                // Against the reserved boundary rather than after the last tab, so it
                // stays put while the tabs beside it change width.
                overflows.append(Overflow(
                    id: .init(paneID: pane.paneID, isLeading: false),
                    rect: CGRect(x: limit - overflowButtonWidth, y: y, width: overflowButtonWidth, height: tabHeight),
                    hidden: Array(pane.tabs[strip.visible.upperBound...]),
                    slot: pane.tabs.count
                ))
            }
        }
        updateTrackingAreas()
        removeAllToolTips()
        for placement in placements {
            addToolTip(placement.rect, owner: self, userData: nil)
        }
        // No `addToolTip` for the buttons: theirs is `HeaderTooltipPanel`, and registering
        // both would mean two tooltips anywhere AppKit's does work.
        //
        // Hover is dropped here rather than preserved. `hoveredButton` is an *index* into
        // the array just rebuilt, so keeping it could light — and describe — a different
        // button than the one under the pointer. It comes back on the next `mouseMoved`,
        // and a re-layout is a model change, not something that happens while the hand is
        // still.
        hoveredButton = nil
        hoveredWindowID = nil
        hoveredCloseWindowID = nil
        hoveredOverflow = nil
        HeaderTooltipPanel.shared.cancel()
        needsDisplay = true
    }

    /// Right-aligned in the tab, and no taller than the tab on a short header.
    private func closeRect(in tab: CGRect) -> CGRect {
        let side = min(closeButtonSide, tab.height)
        return CGRect(x: tab.maxX - 4 - side, y: tab.midY - side / 2, width: side, height: side)
    }

    /// Fixed slots on the right of the header, left to right in
    /// `HeaderButtonKind.slot` order, preceded by the group's own padding.
    /// Reserved whether or not each is drawn.
    private func layOutHeaderButtons(for pane: TabPaneModel, in rect: CGRect) {
        let trailing = rect.maxX - paneInset
        let side = max(0, min(rect.height - 8, buttonSlotWidth - 2 * buttonGlyphInset))
        let plateLeading = trailing - reservedButtonWidth
        // The plate behind the group. Every slot wide unconditionally, which is now simply
        // every button wide — `close` is disabled rather than absent on the only pane, so
        // no slot is ever empty. Kept expressed as the slot count all the same: the
        // group's footprint must not depend on any button's state, or the plate would
        // resize and reflow the tabs the reservation exists to hold still.
        let plate = CGRect(
            x: plateLeading + buttonGroupGap,
            y: rect.minY + 3,
            width: trailing - plateLeading - buttonGroupGap,
            height: max(0, rect.height - 6)
        )
        // Same guard as the buttons: a pane too narrow for the block draws none of
        // it, and must not be left with a plate where the block would have been.
        if plateLeading >= rect.minX {
            paneButtonPlates.append(plate)
        }
        var slotX = plate.minX
        for kind in HeaderButtonKind.allCases.sorted(by: { $0.slot < $1.slot }) {
            let slot = CGRect(x: slotX, y: rect.minY, width: slotWidth(kind), height: rect.height)
            slotX = slot.maxX
            // A pane narrower than its own buttons would put them over its tabs or
            // off its left edge; better to draw none than to draw them wrongly.
            guard slot.minX >= rect.minX else { continue }
            let isEnabled: Bool
            switch kind {
            // Refitting a pane that is already fitted does nothing, so there was never a
            // case to protect by hiding this — only a hole in the middle of the group
            // whenever nothing had been hand-resized.
            case .refit: isEnabled = true
            case .close: isEnabled = pane.canClose
            case .floating: isEnabled = !pane.floatingApps.isEmpty
            case .addColumn, .splitHorizontal: isEnabled = true
            }
            // What a slot has over the standard width goes to the glyph's side and the chip
            // alike, so the count is part of the button rather than beside it.
            let extra = slot.width - buttonSlotWidth
            let glyph = CGRect(
                x: slot.midX - (side + extra) / 2,
                y: slot.midY - side / 2,
                width: side + extra,
                height: side
            )
            // Grown around the glyph, then clamped to the plate's height and to its own
            // slot, so neighbouring chips never touch and none stands proud of the plate
            // on a short header.
            let chipSide = min(side + 2 * buttonGlyphInset - 1, min(plate.height, buttonSlotWidth - 1))
            headerButtons.append(HeaderButton(
                paneID: pane.paneID,
                kind: kind,
                isPending: (kind == .refit && pane.needsRefit) || (kind == .floating && isEnabled),
                count: kind == .floating ? pane.floatingApps.count : 0,
                rect: glyph,
                hoverRect: CGRect(
                    x: slot.midX - (chipSide + extra) / 2,
                    y: plate.midY - chipSide / 2,
                    width: chipSide + extra,
                    height: chipSide
                ),
                isEnabled: isEnabled
            ))
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.imageInterpolation = .high

        // No separator line is drawn between panes: each header is its own view
        // now, so the break is a real gap rather than something painted on.
        for pane in paneRects where pane.isFocused {
            NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: pane.rect.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        }

        for placement in placements {
            draw(placement)
        }
        for overflow in overflows { drawOverflow(overflow) }
        drawDropIndicator()

        // Prompt per empty pane, not once for the whole bar — with separate
        // headers a single centred message would sit in the wrong place. Drawn into
        // what is left after the reserved slots, so it never runs under a button.
        // Asked of the tabs the pane holds, not the ones drawn: a header too narrow for
        // any of them is not a pane with no windows.
        for pane in paneRects where (paneTabCounts[pane.paneID] ?? 0) == 0 {
            drawEmptyState(in: CGRect(
                x: pane.rect.minX,
                y: pane.rect.minY,
                width: max(0, pane.rect.width - reservedButtonWidth - paneInset),
                height: pane.rect.height
            ))
        }

        // A plate under the button group, so the right end of a header reads as a set of
        // controls rather than as more header. A tint of the label colour rather than a
        // fixed grey, for the reason the inactive tab fill uses one: it lifts in dark
        // mode and darkens in light mode, where any single colour is wrong in one of them.
        NSColor.labelColor.withAlphaComponent(0.09).setFill()
        for plate in paneButtonPlates {
            NSBezierPath(roundedRect: plate, xRadius: 5, yRadius: 5).fill()
        }

        // There is deliberately no hairline before the group any more. It was added when
        // the tabs ran straight into the buttons and the right end of a header read as one
        // undifferentiated row — the plate says that now, and better, so a line beside its
        // edge was a second answer to a question already answered.
        for (index, button) in headerButtons.enumerated() {
            drawHeaderButton(
                button.kind,
                in: button.rect,
                hoverRect: button.hoverRect,
                isHovered: index == hoveredButton && button.isEnabled,
                isPending: button.isPending,
                count: button.count,
                isEnabled: button.isEnabled
            )
        }
    }

    /// Tinting is baked into the image rather than composited at draw time: a
    /// `sourceAtop` pass over the button rect would repaint the hover background
    /// along with the glyph.
    private static func tintedSymbol(_ kind: HeaderButtonKind, tint: NSColor) -> NSImage? {
        // 12 pt semibold, up from 11 pt medium. These glyphs are mostly 1 pt strokes, and
        // at 11/medium most of a stroke was partial coverage — measured, the brightest
        // pixel of a button reached 174 where the tab label beside it reached 238. Weight
        // is what fixes that rather than size alone: a thicker stroke puts more pixels at
        // full ink, which is what "brighter" actually means here.
        tintedSymbol(kind.symbolName, description: kind.tooltip, pointSize: 12, weight: .semibold, tint: tint)
    }

    private static func tintedSymbol(
        _ symbolName: String,
        description: String,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        tint: NSColor
    ) -> NSImage? {
        guard let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: description
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) else {
            return nil
        }
        return NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            tint.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    /// Both states of every glyph, rendered once. Ten small images beat
    /// re-tinting on each repaint, and repaints happen on every hover change.
    ///
    /// Normal is **`labelColor`, not `secondaryLabelColor`** — full strength, the same as
    /// every tab title in the same header. At the secondary colour the buttons were
    /// dimmer than all the text around them, which reads as *disabled* rather than as
    /// quiet: these are the only way to shape a space, so looking unavailable is the one
    /// thing they must not do. White is for the accent chip, hovered or pending.
    private static let symbols: [String: NSImage] = {
        var result: [String: NSImage] = [:]
        for kind in HeaderButtonKind.allCases {
            if let normal = tintedSymbol(kind, tint: .labelColor) {
                result["\(kind.rawValue)"] = normal
            }
            if let onChip = tintedSymbol(kind, tint: .white) {
                result["\(kind.rawValue)-on-chip"] = onChip
            }
        }
        return result
    }()

    /// The accent, 30% towards black: white on it measures 6.5:1, and it stays visibly
    /// apart from the plain accent of a hovered button. Read on each draw, since the
    /// accent is the user's to change.
    private static var pendingFill: NSColor {
        NSColor.controlAccentColor.blended(withFraction: 0.3, of: .black) ?? .controlAccentColor
    }

    private func drawHeaderButton(
        _ kind: HeaderButtonKind,
        in rect: CGRect,
        hoverRect: CGRect,
        isHovered: Bool,
        isPending: Bool,
        count: Int,
        isEnabled: Bool
    ) {
        if isHovered || isPending {
            // Accent, not a grey wash. The same finding as `ColumnDividerView`: over a
            // frosted plate on arbitrary wallpaper, a grey subtle enough not to look like
            // a bug is invisible — and now that the group has a plate of its own, a wash
            // at 0.14 was barely a change against it at all. Accent plus a white glyph is
            // also the vocabulary the active tab already uses.
            //
            // Pending is the same chip, darker. It was an accent *glyph* on the bare plate
            // until 2026-12-13: over a real wallpaper the plate is a mid-tone, as bright as
            // the accent itself, and no shade of blue reads as a 1 pt stroke on that. White
            // on a dark fill does not depend on what is behind the header.
            (isHovered ? .controlAccentColor : Self.pendingFill).setFill()
            // From the chip's own size, not a constant: clamped to a short header the
            // chip gets small, and a fixed 5 pt turned it into a circle.
            let radius = min(5, hoverRect.height / 4)
            NSBezierPath(roundedRect: hoverRect, xRadius: radius, yRadius: radius).fill()
        }
        // On either chip the glyph has to be white to be legible at all.
        let isOnChip = isHovered || isPending
        guard let symbol = Self.symbols[isOnChip ? "\(kind.rawValue)-on-chip" : kind.rawValue] else { return }
        let size = symbol.size
        var glyphX = rect.midX - size.width / 2
        if count > 0 {
            // One digit has to do: the slot's width is fixed, and past nine the number is
            // not what anyone reads.
            let text = (count > 9 ? "9+" : "\(count)") as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: isOnChip ? NSColor.white : .labelColor,
            ]
            let textSize = text.size(withAttributes: attributes)
            let gap: CGFloat = 2
            glyphX = rect.midX - (size.width + gap + textSize.width) / 2
            text.draw(at: CGPoint(x: glyphX + size.width + gap, y: rect.midY - textSize.height / 2), withAttributes: attributes)
        }
        // Disabled is the **enabled glyph drawn faintly**, not a third tinted image, and
        // that is a compositing fact rather than a shortcut. `tintedSymbol` fills
        // `sourceAtop` over an already-black template, so a translucent tint blends towards
        // black — which dims a white glyph in dark mode and does nothing at all in light
        // mode, where `labelColor` is already black. Dropping the *draw* fraction instead
        // lets the plate and the wallpaper show through, which is the same in both modes.
        symbol.draw(
            in: CGRect(
                x: glyphX,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            ),
            from: .zero,
            operation: .sourceOver,
            fraction: isEnabled ? 1 : Self.disabledGlyphFraction
        )
    }

    /// How much of a disabled glyph is drawn. Measured offscreen against this view, ink at
    /// the glyph's strongest pixel: **dark mode** over a #202020 wallpaper, enabled 216 and
    /// disabled 123; **light mode** over #E8E8E8, enabled 1 and disabled 139 against a
    /// background of 232. Both directions land where a disabled control should — plainly
    /// dimmer than the three live buttons beside it, and nowhere near vanishing into the
    /// plate, which would put us back to a slot that looks like it failed to draw. The
    /// fraction is a much smaller lever than it looks: antialiasing compresses everything,
    /// and 0.25 only moved dark-mode ink to 109. This is the one thing the app draws
    /// deliberately faint, which is why the number has its measurement next to it.
    private static let disabledGlyphFraction: CGFloat = 0.35

    /// The placeholder in a pane with no tabs. Three tiers, by what fits: the
    /// instruction, then the bare state, then nothing — a clipped or overlapping
    /// message would be worse than an empty header.
    ///
    /// Full `labelColor`, not a dimmed variant: the tabs around it are drawn at full
    /// strength, and a placeholder fainter than they are reads as a rendering fault
    /// rather than as the one thing in the header worth reading.
    private func drawEmptyState(in rect: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.labelColor,
        ]
        let full = "No windows, drag some windows into this pane"
        let short = "No windows"
        let message = full.size(withAttributes: attributes).width + 16 <= rect.width ? full : short
        let size = message.size(withAttributes: attributes)
        guard size.width + 8 <= rect.width else { return }
        message.draw(
            at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: attributes
        )
    }

    /// The tab as it is drawn now, for the drag ghost — by the same drawing code, so the
    /// copy under the pointer cannot drift from the real thing.
    private func image(of placement: Placement) -> NSImage {
        NSImage(size: placement.rect.size, flipped: false) { [self] _ in
            let transform = NSAffineTransform()
            transform.translateX(by: -placement.rect.minX, yBy: -placement.rect.minY)
            transform.concat()
            drawTab(placement)
            return true
        }
    }

    /// Whether the tab being dragged would land past this button's end of the pane. The
    /// button lights up then, in place of an insertion bar: the spot it would mark is
    /// among the hidden tabs.
    private func isDropTarget(_ overflow: Overflow) -> Bool {
        dropIndicator?.paneID == overflow.id.paneID && dropIndicator?.slot == overflow.slot
    }

    /// An accent bar in the gap a dragged tab would land in.
    private func drawDropIndicator() {
        guard let indicator = dropIndicator, !overflows.contains(where: isDropTarget),
              let pane = paneRects.first(where: { $0.paneID == indicator.paneID }) else { return }
        let x = TabSlots.indicatorX(
            slot: indicator.slot,
            drawn: placements.filter { $0.paneID == indicator.paneID }.map(\.rect),
            first: stripStarts[indicator.paneID] ?? 0,
            spacing: tabSpacing,
            emptyX: pane.rect.minX + paneInset
        )
        // 2 pt proud of the tabs at either end, which now fill the header to its inset.
        let height = max(0, pane.rect.height - 2 * tabVerticalInset + 4)
        let bar = CGRect(x: x - 1.5, y: pane.rect.midY - height / 2, width: 3, height: height)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
    }

    private func draw(_ placement: Placement) {
        // The dragged tab stays in its place, faded, until the drop moves it: the row
        // does not reflow under the pointer mid-drag, and the gap beside it is still a
        // target meaning "leave it here".
        if placement.tab.windowID == draggedWindowID {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current?.cgContext.setAlpha(0.35)
            drawTab(placement)
            return
        }
        drawTab(placement)
    }

    private func drawTab(_ placement: Placement) {
        let isHovered = placement.tab.windowID == hoveredWindowID
        let path = NSBezierPath(roundedRect: placement.rect, xRadius: 5, yRadius: 5)
        // Three levels, not two: the active tab of the focused pane, the active
        // tab of every other pane, and everything else. An unfocused pane must
        // still say which of its windows is in front — that is what its tab bar is
        // for — but it must not compete with the pane you are actually working in.
        let isStronglyActive = placement.tab.isActive && placement.isPaneFocused

        if isStronglyActive {
            NSColor.controlAccentColor.withAlphaComponent(0.70).setFill()
        } else if placement.tab.isActive {
            NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.3).setFill()
        } else {
            // A faint tint of the label colour, not a control fill: `controlColor`
            // is a near-opaque light grey that reads as a raised, lit chip on top
            // of the vibrant header, so a row of inactive tabs drew more attention
            // than the one active tab. This darkens in light mode and lifts in
            // dark mode, and stays clearly behind both accent states.
            NSColor.labelColor.withAlphaComponent(0.2).setFill()
        }
        path.fill()

        // A hairline keeps the dimmed active tab legible against a busy wallpaper,
        // where a 30% wash alone can disappear.
        if placement.tab.isActive, !placement.isPaneFocused {
            NSColor.controlColor.withAlphaComponent(0.70).setStroke()
            path.lineWidth = 1
            path.stroke()
        }

        var textX = placement.rect.minX + 6
        let textLimit = placement.closeRect.map { $0.minX - 2 } ?? (placement.rect.maxX - 6)
        // The floating-apps button's glyph, ahead of the app icon. Dropped where it would
        // leave the title less than the two or three letters a tab at minimum width gets.
        let iconWidth: CGFloat = placement.tab.icon == nil ? 0 : 14 + 5
        if placement.tab.isFloating, let symbol = Self.floatingSymbol,
           textLimit - textX - symbol.size.width - 4 - iconWidth >= 24 {
            let size = symbol.size
            symbol.draw(in: CGRect(x: textX, y: placement.rect.midY - size.height / 2, width: size.width, height: size.height))
            textX += size.width + 4
        }
        if let icon = placement.tab.icon {
            let iconRect = CGRect(x: textX, y: placement.rect.midY - 7, width: 14, height: 14)
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: placement.tab.isActive ? 1.0 : 0.55)
            textX = iconRect.maxX + 5
        }

        drawCloseButton(of: placement, isOnAccent: isStronglyActive)

        let availableWidth = textLimit - textX
        guard availableWidth > 8 else { return }
        let paragraph = NSMutableParagraphStyle()
        // At the minimum width an ellipsis is as wide as the letters it replaces, and left
        // some tabs showing nothing else. Cut there instead: two or three letters.
        paragraph.lineBreakMode = availableWidth < 32 ? .byClipping : .byTruncatingTail
        // White only reads correctly on the saturated accent fill; the dimmed
        // active tab keeps the normal label colour; inactive tabs recede to the
        // secondary colour so the row reads as background until you look at it.
        let textColor: NSColor
        if isStronglyActive {
            textColor = .white
        } else if placement.tab.isActive {
            textColor = .labelColor
        } else {
            textColor = .labelColor
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: placement.tab.isActive ? .semibold : .regular),
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]
        let text = placement.tab.displayTitle as NSString
        let textHeight = text.size(withAttributes: attributes).height
        text.draw(
            in: CGRect(x: textX, y: placement.rect.midY - textHeight / 2, width: availableWidth, height: textHeight),
            withAttributes: attributes
        )
    }

    private static let floatingSymbol = tintedSymbol(
        HeaderButtonKind.floating.symbolName, description: "Floating window", pointSize: 9, weight: .medium, tint: .systemOrange
    )

    private static func closeSymbol(tint: NSColor) -> NSImage? {
        tintedSymbol("xmark", description: "Close tab", pointSize: 8, weight: .bold, tint: tint)
    }
    private static let closeSymbols = (normal: closeSymbol(tint: .labelColor), onAccent: closeSymbol(tint: .white))

    private func drawCloseButton(of placement: Placement, isOnAccent: Bool) {
        guard let rect = placement.closeRect else { return }
        let isHovered = placement.tab.windowID == hoveredCloseWindowID
        if isHovered {
            // The header buttons' accent chip, except on the one tab that is already
            // accent-filled, where it would disappear.
            (isOnAccent ? NSColor.white.withAlphaComponent(0.35) : .controlAccentColor).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        }
        guard let symbol = isHovered || isOnAccent ? Self.closeSymbols.onAccent : Self.closeSymbols.normal else { return }
        let size = symbol.size
        symbol.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
    }

    /// An inactive tab's fill, because it stands in the row for tabs that are there;
    /// the header buttons' accent when hovered, because it is pressed like one.
    private func drawOverflow(_ overflow: Overflow) {
        let isHovered = hoveredOverflow == overflow.id || isDropTarget(overflow)
        (isHovered ? NSColor.controlAccentColor : .labelColor.withAlphaComponent(0.2)).setFill()
        NSBezierPath(roundedRect: overflow.rect, xRadius: 5, yRadius: 5).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: isHovered ? NSColor.white : .labelColor,
        ]
        // The chevrons point at the tabs. A header too narrow for any tab has the one
        // button, standing for all of them.
        let text = (overflow.id.isLeading ? "«" : "»") + "\(overflow.hidden.count)" as NSString
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: CGPoint(x: overflow.rect.midX - size.width / 2, y: overflow.rect.midY - size.height / 2),
            withAttributes: attributes
        )
    }

    // MARK: - Menus

    /// The tabs hidden past this end, in tab order.
    ///
    /// An `NSMenu`, though the palette is the only menu of *destinations*: this is a piece
    /// of the tab strip, its rows are tabs, and choosing one does what clicking it would.
    private func showOverflowMenu(_ overflow: Overflow) {
        popUpMenu(overflow.hidden.map(menuItem(for:)), below: overflow.rect)
    }

    private func showFloatingMenu(below rect: CGRect) {
        let items = floatingApps.map { item in
            menuItem(item.app.name, icon: item.icon, action: #selector(selectFloatingApp(_:)), value: item.app.id)
        }
        popUpMenu(items, below: rect)
    }

    private func popUpMenu(_ items: [NSMenuItem], below rect: CGRect) {
        let menu = NSMenu()
        menu.items = items
        openMenu = menu
        menu.popUp(positioning: nil, at: CGPoint(x: rect.minX, y: rect.minY - 4), in: self)
    }

    private func menuItem(for tab: TabItem) -> NSMenuItem {
        let item = menuItem(tab.displayTitle, icon: tab.icon, action: #selector(selectHiddenTab(_:)), value: tab.windowID)
        // Only in a header too narrow to draw any tab is the active one in here.
        item.state = tab.isActive ? .on : .off
        return item
    }

    private func menuItem(_ title: String, icon: NSImage?, action: Selector, value: Any) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        // A copy: the icon is the shared cached one, and the headers draw it at their own size.
        if let icon = icon?.copy() as? NSImage {
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
        }
        return item
    }

    @objc private func selectHiddenTab(_ sender: NSMenuItem) {
        guard let windowID = sender.representedObject as? WindowID else { return }
        onSelectHiddenTab?(windowID)
    }

    @objc private func selectFloatingApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        onSelectFloatingApp?(id)
    }

    /// An open menu would be left on a desktop it says nothing about, and a close button
    /// pressed but not yet released is no longer there to release over.
    func headerWasHidden() {
        pressedCloseWindowID = nil
        openMenu?.cancelTracking()
    }

    // MARK: - Interaction

    /// Only the headers themselves are clickable; the breaks between them are not.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        guard paneRects.contains(where: { $0.rect.contains(local) }) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        // Anything the user actually presses dismisses the label: it has done its job, and
        // half of these buttons change the layout under it.
        HeaderTooltipPanel.shared.cancel()
        let point = convert(event.locationInWindow, from: nil)
        // Before the tabs: the buttons sit inside their pane's header, and the last
        // tab's rect can reach them once tabs are at their minimum width. A *disabled*
        // button swallows its click rather than falling through, which is what the
        // absent one used to do — falling through selects the pane and raises a window,
        // and answering a press on a dead control by raising something is worse than
        // answering it with nothing.
        if let button = headerButtons.first(where: { $0.rect.contains(point) }) {
            guard button.isEnabled else { return }
            switch button.kind {
            case .floating: showFloatingMenu(below: button.hoverRect)
            case .refit: onRefitPane?(button.paneID)
            case .addColumn: onAddColumn?(button.paneID)
            case .splitHorizontal: onSplitPane?(button.paneID)
            case .close: onClosePane?(button.paneID)
            }
            return
        }
        if let overflow = overflows.first(where: { $0.rect.contains(point) }) {
            showOverflowMenu(overflow)
            return
        }
        if let placement = placements.first(where: { $0.rect.contains(point) }) {
            // Neither selects the tab nor starts a drag: closing a background tab should
            // not bring its window forward first.
            if placement.closeRect?.contains(point) == true {
                pressedCloseWindowID = placement.tab.windowID
                return
            }
            // Selected on the press, as before; a press that goes on to travel becomes
            // a drag of the tab it selected, the way a browser tab behaves.
            pressedTab = (placement.tab.windowID, point)
            isDraggingTab = false
            onSelectTab?(placement.tab.windowID)
            return
        }
        if let pane = paneRects.first(where: { $0.rect.contains(point) }) {
            onSelectPane?(pane.paneID)
        }
    }

    /// AppKit keeps delivering the drag to the view that took the press, even once the
    /// pointer has left this panel for another band or another display — which is
    /// why this only *reports* the pointer and the controller resolves the target
    /// across every panel.
    override func mouseDragged(with event: NSEvent) {
        guard let pressed = pressedTab else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !isDraggingTab {
            guard hypot(point.x - pressed.at.x, point.y - pressed.at.y) >= tabDragThreshold else { return }
            isDraggingTab = true
            HeaderTooltipPanel.shared.cancel()
            if let placement = placements.first(where: { $0.tab.windowID == pressed.windowID }) {
                TabDragGhostPanel.shared.begin(
                    image: image(of: placement),
                    grabbedAt: CGPoint(x: pressed.at.x - placement.rect.minX, y: pressed.at.y - placement.rect.minY)
                )
            }
        }
        TabDragGhostPanel.shared.follow(NSEvent.mouseLocation)
        // Set on every event, not once: we are never the active app, so the frontmost
        // app re-asserts its own cursor as the pointer moves (see `ColumnDividerView`).
        NSCursor.closedHand.set()
        onTabDragMoved?(pressed.windowID, DisplayGeometry.mouseLocationAX)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            pressedTab = nil
            isDraggingTab = false
            pressedCloseWindowID = nil
        }
        if let pressed = pressedCloseWindowID {
            let point = convert(event.locationInWindow, from: nil)
            if closeButton(at: point) == pressed { onTabCloseButton?(pressed) }
            return
        }
        guard isDraggingTab, let pressed = pressedTab else { return }
        TabDragGhostPanel.shared.end()
        NSCursor.arrow.set()
        onTabDragEnded?(pressed.windowID, DisplayGeometry.mouseLocationAX)
    }

    /// The tab whose close button is at `point`.
    private func closeButton(at point: CGPoint) -> WindowID? {
        placements.first { $0.closeRect?.contains(point) == true }?.tab.windowID
    }

    /// Abandons a drag that started here without dropping it, and says so — the drag
    /// state lives in `DragCoordinator`, and left set it would keep the placeholders
    /// hidden and the detach-on-drag-out path muted until some later drag ended.
    func cancelTabDrag() {
        guard isDraggingTab, let pressed = pressedTab else { return }
        TabDragGhostPanel.shared.end()
        NSCursor.arrow.set()
        pressedTab = nil
        isDraggingTab = false
        onTabDragCancelled?(pressed.windowID)
    }

    /// The pane and slot under an AX point, if it is over one of this view's headers.
    /// A slot is a gap between tabs as drawn — see `ColumnStacks.assign(_:to:slot:)`.
    func dropSlot(atAX point: CGPoint) -> (paneID: PaneID, slot: Int)? {
        let local = CGPoint(x: point.x - originAX.x, y: bounds.height - (point.y - originAX.y))
        guard let pane = paneRects.first(where: { $0.rect.contains(local) }) else { return nil }
        // At and beyond a button is that end of the pane, not the gap beside it.
        for overflow in overflows where overflow.id.paneID == pane.paneID {
            let isPast = overflow.id.isLeading ? local.x <= overflow.rect.maxX : local.x >= overflow.rect.minX
            if isPast { return (pane.paneID, overflow.slot) }
        }
        let slot = TabSlots.slot(
            atX: local.x,
            drawn: placements.filter { $0.paneID == pane.paneID }.map(\.rect),
            first: stripStarts[pane.paneID] ?? 0,
            total: paneTabCounts[pane.paneID] ?? 0
        )
        return (pane.paneID, slot)
    }

    func showTabDrag(dragging windowID: WindowID?, indicator: (paneID: PaneID, slot: Int)?) {
        let changed = draggedWindowID != windowID
            || dropIndicator?.paneID != indicator?.paneID
            || dropIndicator?.slot != indicator?.slot
        guard changed else { return }
        draggedWindowID = windowID
        dropIndicator = indicator
        needsDisplay = true
    }

    /// Middle-press arms a close; `otherMouseUp` commits it.
    ///
    /// Deliberately not the act-on-down convention the rest of this view
    /// follows: this gesture can destroy unsaved work, so releasing away from
    /// the tab has to call it off. Nothing is armed by a header button or a
    /// bare pane header — middle-clicking those does nothing at all.
    override func otherMouseDown(with event: NSEvent) {
        // `otherMouse*` is every button past the first two, so the thumb
        // back/forward buttons arrive here as well. Only the wheel closes tabs.
        guard event.buttonNumber == 2 else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard !headerButtons.contains(where: { $0.rect.contains(point) }) else { return }
        pendingCloseWindowID = placements.first { $0.rect.contains(point) }?.tab.windowID
    }

    /// Right-press on a tab opens the action palette **for that tab**, rather than
    /// for whatever window happens to be focused.
    ///
    /// Deliberately not `menu(for:)` and an `NSMenu`: the palette *is* the menu here,
    /// and a second implementation of the same destinations is the thing to avoid.
    /// Deliberately no activation either — acting on a tab without switching to it is
    /// the whole point of the gesture.
    ///
    /// Only a tab opens it, exactly as only a tab arms a middle-click: the subject is
    /// always the tab that was pressed, so there is nothing to act on from the bare
    /// part of a header. `hitTest` already declines everything outside a header, so a
    /// press in the break between two headers still reaches the window underneath.
    override func rightMouseDown(with event: NSEvent) {
        HeaderTooltipPanel.shared.cancel()
        let point = convert(event.locationInWindow, from: nil)
        // Same guard as `otherMouseDown`, for the same reason: the last tab's rect can
        // reach the reserved button slots once tabs are at their minimum width. Disabled
        // included — a dim button is still a button, and the palette is not what pressing
        // one should open.
        guard !headerButtons.contains(where: { $0.rect.contains(point) }) else { return }
        guard let placement = placements.first(where: { $0.rect.contains(point) }) else { return }
        onTabContextMenu?(placement.tab.windowID)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        guard let armed = pendingCloseWindowID else { return }
        pendingCloseWindowID = nil
        let point = convert(event.locationInWindow, from: nil)
        let released = placements.first { $0.rect.contains(point) }?.tab.windowID
        guard released == armed else { return }
        onCloseTab?(armed)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let hovered = placements.first { $0.rect.contains(point) }?.tab.windowID
        // Disabled buttons are hovered too: no chip is painted for them, but the tooltip
        // saying why they are dim is the whole point of drawing them at all.
        let button = headerButtons.firstIndex { $0.rect.contains(point) }
        let close = closeButton(at: point)
        let overflow = overflows.first { $0.rect.contains(point) }?.id
        guard hovered != hoveredWindowID || button != hoveredButton
            || close != hoveredCloseWindowID || overflow != hoveredOverflow else { return }
        hoveredWindowID = hovered
        hoveredButton = button
        hoveredCloseWindowID = close
        hoveredOverflow = overflow
        updateButtonTooltip()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        // Leaving the strip disarms a pending close: the release will land on
        // some other app's window and must not be read as a commit.
        pendingCloseWindowID = nil
        HeaderTooltipPanel.shared.cancel()
        guard hoveredWindowID != nil || hoveredButton != nil || hoveredOverflow != nil else { return }
        hoveredWindowID = nil
        hoveredButton = nil
        hoveredCloseWindowID = nil
        hoveredOverflow = nil
        needsDisplay = true
    }

    /// Arm or dismiss the tooltip for whichever button is hovered — the overflow button
    /// included, whose `»5` is a count with nothing on screen saying of what.
    ///
    /// Called only when the hovered button actually *changed*, so resting on one button
    /// re-times nothing — `mouseMoved` returns early while the answer is the same, which
    /// is what makes a 0.5 s delay reachable at all with a moving pointer.
    private func updateButtonTooltip() {
        if let overflow = overflows.first(where: { $0.id == hoveredOverflow }), let window {
            let count = overflow.hidden.count
            // The one button of a header with no tab drawn has no side to name.
            let isAll = count == paneTabCounts[overflow.id.paneID]
            let side = isAll ? "" : overflow.id.isLeading ? " to the left" : " to the right"
            let text = (count == 1 ? "1 more tab" : "\(count) more tabs") + side
            let onScreen = window.convertToScreen(convert(overflow.rect, to: nil))
            return HeaderTooltipPanel.shared.schedule(text: text, anchor: onScreen)
        }
        guard let index = hoveredButton, headerButtons.indices.contains(index), let window else {
            return HeaderTooltipPanel.shared.cancel()
        }
        let button = headerButtons[index]
        // Screen coordinates, because the panel places itself against `NSScreen`. Via the
        // window rather than by hand: this view's own origin is the union of the band's
        // header rects, which is not the panel's origin on any display but the first.
        let onScreen = window.convertToScreen(convert(button.hoverRect, to: nil))
        // The pending state is explained here, because this is the only place it can be.
        // `refit` drawn in the accent colour is otherwise a colour with no legend — and
        // the thing it is reporting (a window sticking out from behind its tab-mates) is
        // exactly what someone would come looking for an explanation of.
        let text: String
        if !button.isEnabled {
            text = button.kind.disabledReason
        } else if button.kind == .refit, button.isPending {
            text = "\(button.kind.tooltip) — one has been resized by hand"
        } else {
            text = button.kind.tooltip
        }
        HeaderTooltipPanel.shared.schedule(text: text, anchor: onScreen)
    }

    /// Tooltip with the full title, since tabs truncate aggressively.
    ///
    /// **Tabs only.** The buttons' own labels go through `HeaderTooltipPanel`, which is a
    /// panel we place ourselves — see that file for why `addToolTip` never showed them.
    /// The tabs are left on the AppKit path deliberately: a truncated title is still
    /// readable in `--inspect` and in the palette, so it is not the only place that
    /// information exists, and one unexplained mechanism is enough.
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        placements.first { $0.rect.contains(point) }?.tab.displayTitle ?? ""
    }
}
