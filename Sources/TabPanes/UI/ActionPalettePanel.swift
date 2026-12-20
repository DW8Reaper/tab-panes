import AppKit
import TabPanesCore

/// One selectable line in the palette.
struct PaletteRow {
    let title: String
    /// SF Symbol name for the leading glyph.
    let symbol: String
    /// Dimmed and trailing: the reason a row is disabled, or a locator like
    /// "3 tabs". Truncated rather than wrapped — the full sentence goes in
    /// `help`, and a refusal that actually happens gets `showFailure` instead.
    var detail: String?
    /// The digit that picks this row from the keyboard, if it has one. Capped at 9
    /// by the caller, since nothing above that can be typed. Only the **detail**
    /// list ever carries digits, and only one detail list is ever on screen, which
    /// is what makes them unambiguous.
    var digit: Int?
    var isChecked = false
    var isEnabled = true
    /// The full sentence behind `detail`, for the row's tooltip.
    var help: String?
    /// Non-nil makes this row a **group**: a rail entry whose children fill the
    /// detail pane beside it. Every rail entry has children by construction — see
    /// `PaletteContent`.
    var children: [PaletteRow]?
    /// The heading above the children, when the rail's own label has to be shorter than
    /// the full phrase. The rail is 162 pt and `Send window to desktop` does not fit in
    /// it; the heading has the whole width of the detail column and can say it properly.
    /// Defaults to `title`.
    var listTitle: String?
    /// Turns the row into a **button strip**: a leading label and a segmented
    /// control, rather than one row per state. Only the footer uses this.
    var segments: PaletteSegments?
    var action: () -> Void = {}
}

extension PaletteRow {
    /// Greyed out, with the reason in the trailing detail.
    mutating func disable(_ reason: String) {
        isEnabled = false
        detail = reason
    }

    /// Every row that would touch a window is dead while the app is paused, and says
    /// why in its tooltip — the readiness condition still failing.
    mutating func markPaused(_ summary: String?) {
        disable("paused")
        help = summary
    }
}

/// A two-or-more-state choice shown as one row.
struct PaletteSegments {
    let labels: [String]
    let selected: Int
    /// The palette hides before this runs, exactly as it does for an ordinary row.
    let onSelect: (Int) -> Void
}

/// Everything the palette draws, in the three regions it has.
///
/// **The split between `groups` and `footer` is the whole shape of this panel.** A
/// master/detail layout assumes every rail entry has a detail to show, and four of our
/// actions have none: Layout is a two-state control, and Close tab, Settings and Quit
/// simply happen. Putting those in the rail would mean designing an empty detail pane —
/// so they are not in the rail. `groups` holds only what has a list, which makes an empty
/// detail pane impossible by construction, and `footer` holds the rest as a control strip
/// where a one-click action is what the region is *for*.
///
/// It also puts Layout where it belongs. It was the first row of a list of rows while
/// being the only one that neither highlights nor opens anything — an anomaly in a menu,
/// and unremarkable in a strip of controls.
struct PaletteContent {
    /// The subject window's app icon. Identifies the window faster than its name does,
    /// and buys the title a single line.
    var icon: NSImage?
    /// The window every row acts on.
    var title: String
    /// The space, the display, and where the subject sits in it.
    var subtitle: String
    /// Rail entries. **Each must have `children`**; one without them would select to a
    /// blank pane, which is the failure mode this shape exists to avoid.
    var groups: [PaletteRow]
    /// The control strip. Leaves act on one click; at most one carries `segments`.
    ///
    /// Drawn **above** the rail and its list, which is the one thing about this panel that
    /// is about the hand rather than the eye: the list's length varies by group, so
    /// anything below it moves as the pointer crosses the rail. A target that shifts while
    /// you reach for it is the worst thing a menu can do, so the fixed things go first and
    /// the varying thing goes last.
    var footer: [PaletteRow]
}

/// The action palette: a floating rounded rect listing every action that needs a
/// destination named, summoned by `HotkeyAction.showActionPalette` or by right-clicking
/// a tab.
///
/// It exists because `moveWindowToSpaceLeft/Right` — the two chords it replaced — could
/// only step one desktop at a time and clamped at the ends, so reaching desktop 4 from
/// desktop 1 was three separate ~0.85 s gestures on a four-modifier chord with nothing on
/// screen to say where the window would land. Everything here is named and absolute.
///
/// **There is no child window any more.** The numbered groups used to open a
/// `PaletteSubmenuPanel` beside the palette, and most of the code was spent on the
/// consequences: the two panels had to *overlap by a few points* so the pointer never
/// crossed bare desktop between them, the submenu had to be a child window that
/// deliberately could not become key while the palette dispatched its keystrokes, the
/// hover rules had to distinguish "left the owner row" from "entered a sibling", and two
/// frames had to be positioned against a screen edge instead of one. Folding the list into
/// the panel deletes all of that rather than tuning it — and it means the destinations are
/// never hidden, where before the first step into any group was blind.
///
/// **It activates the app, and that is deliberate.** Every other panel in this app is
/// furniture that must never take focus, and `.nonactivatingPanel` is what guarantees
/// that. But a palette summoned by a keystroke has to answer the keyboard, and an app that
/// is not the active application receives no key events at all. So `show` calls
/// `NSApp.activate`, exactly as `TextWindowController` already does for Settings and the
/// Inspector, and `hidePanel` hands activation back. Safe in both directions:
/// `WindowRegistry.appActivated` ignores our own pid, so nothing in the tab model moves,
/// and the subject window is resolved by the caller *before* the palette is shown, so our
/// taking focus cannot change what a row acts on.
///
/// `.nonactivatingPanel` still earns its place: a *click* on a row then does not
/// re-activate us on top of whatever the action is about to do.
final class ActionPalettePanel: OverlayPanel {
    /// Content width. The rail plus a detail column wide enough for `Desktop 6` with a
    /// reason beside it. Wider than the 368 it was as a single column, which is the price
    /// of the list always being visible.
    private static let width: CGFloat = 496
    /// The rail. Sized to the longest group title (`Send window to desktop`) rather than
    /// to a fraction of the panel, so it does not grow with the detail column.
    private static let railWidth: CGFloat = 162
    private static let inset: CGFloat = 12
    private static let columnGap: CGFloat = 9

    private static var contentWidth: CGFloat { width - inset * 2 }
    private static var detailWidth: CGFloat {
        contentWidth - railWidth - columnGap * 2 - 1
    }

    /// Which region the keyboard is in. `⇥` cycles; the arrows act inside one.
    private enum Focus {
        case rail
        case detail
        case footer
    }

    private let background = NSVisualEffectView()

    private var content = PaletteContent(title: "", subtitle: "", groups: [], footer: [])
    /// Which rail entry owns the visible detail list. Always valid when `groups` is
    /// non-empty, because the panel opens with the first one showing rather than with a
    /// blank pane.
    private var openGroup = 0
    private var focus: Focus = .detail

    private var railViews: [PaletteRowView] = []
    private var detailViews: [PaletteRowView] = []
    private var footerViews: [PaletteRowView] = []
    /// Held by reference rather than as an index: three lists, and an index would have to
    /// say which one it belonged to.
    private var selection: PaletteRowView?
    private var detailStack: NSStackView?
    private var hintLabel: NSTextField?

    /// Watches for a click in another application. A *global* monitor sees only events
    /// destined elsewhere, so anything it reports is already "outside" — the frame is
    /// re-checked anyway, because belt and braces here costs a line.
    private var outsideClickMonitor: Any?
    /// Where the palette last appeared, so `showFailure` can follow it there rather than
    /// guessing at `NSScreen.main`.
    private var lastScreen: NSScreen?
    /// `orderOut` posts `windowDidResignKey`, which dismisses — so hiding would re-enter
    /// hiding. `isVisible` alone is not a guard to rely on for that: it depends on when
    /// AppKit flips it relative to the notification.
    private var isHiding = false

    init() {
        super.init(
            level: PanelLevel.actionPalette,
            contentRect: CGRect(x: 0, y: 0, width: Self.width, height: 200),
            hasShadow: true,
            // A borderless panel refuses key status by default, and the whole point of
            // this one is that it answers the keyboard.
            acceptsKey: true
        )
        contentView = background.styledAsBackdrop(.hudWindow, cornerRadius: 12)
        delegate = self
    }

    // MARK: - Showing

    var isShowing: Bool { isVisible }

    /// - Parameter screen: the display owning the menu bar — the fallback for *where to
    ///   draw*, used only when the pointer's own screen cannot be resolved. Deliberately
    ///   not `NSScreen.main`: that is right for the restore prompt and wrong here.
    ///
    /// **Where it appears and what it acts on are two questions with two answers.** It is
    /// drawn at the pointer, because that is the shortest distance for the hand that is
    /// about to choose from it. It *acts* on the display the trigger named — the menu bar's
    /// for the chord, the header's own for a right-clicked tab. Those diverge the moment
    /// the pointer is elsewhere, and what stops that misleading anyone is that the
    /// subtitle **names the display it means**.
    func show(_ content: PaletteContent, on screen: NSScreen?) {
        self.content = content
        openGroup = 0
        // The fast path is picking a destination, so the keyboard starts in the list
        // rather than on the rail. The rail still shows which list is open.
        focus = content.groups.isEmpty ? .footer : .detail
        build()
        positionNearPointer(fallback: screen)
        present()
    }

    /// A refused move, in place of the rows. `WindowSpaceMover.Failure.reason` is already a
    /// full sentence, and putting it on screen is the difference between "the shortcut does
    /// nothing" and knowing which permission or which app is the problem.
    func showFailure(_ reason: String) {
        install(failureContent(reason))
        positionNearPointer(fallback: lastScreen)
        present()
    }

    func hidePanel() {
        guard isVisible, !isHiding else { return }
        isHiding = true
        defer { isHiding = false }
        removeOutsideClickMonitor()
        orderOut(nil)
        // Hand activation back to whoever had it. Without this the app stays active with no
        // window on screen, which reads as the user's app having lost focus for no reason.
        NSApp.deactivate()
    }

    private func present() {
        // The keyboard is the point of this panel, and an inactive app receives no key
        // events at all — see `presentFromAgent`.
        presentFromAgent()
        installOutsideClickMonitor()
    }

    /// At the pointer, the way a context menu is: top-left corner just past it, so the
    /// first row is a few points from where the hand already is. It was centred on the
    /// display before, which on a 49-inch display is a long way from wherever the user was
    /// working.
    ///
    /// Flips rather than slides where it does not fit — left of the pointer at the right
    /// edge, above it at the bottom — and only then clamps, so the panel is always wholly
    /// on one screen and never half over a bezel.
    ///
    /// `NSEvent.mouseLocation` is AppKit coordinates, as is every frame here. Nothing in
    /// this method may come from a `CGEvent`, which is already AX coordinates — mixing the
    /// two is the trap `DisplayGeometry` exists for.
    private func positionNearPointer(fallback: NSScreen?) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) }
            ?? fallback ?? lastScreen ?? NSScreen.main ?? NSScreen.screens.first
        lastScreen = screen
        guard let visible = screen?.visibleFrame else { return }

        let size = frame.size
        let gap: CGFloat = 8
        var x = pointer.x + gap
        if x + size.width > visible.maxX { x = pointer.x - size.width - gap }
        // AppKit's y grows upward, so "below the pointer" is a *smaller* y.
        var y = pointer.y - size.height - gap
        if y < visible.minY { y = pointer.y + gap }

        x = min(max(x, visible.minX), max(visible.minX, visible.maxX - size.width))
        y = min(max(y, visible.minY), max(visible.minY, visible.maxY - size.height))
        setFrameOrigin(CGPoint(x: x.rounded(), y: y.rounded()))
    }

    // MARK: - Building

    private func install(_ view: NSView) {
        background.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(view)
        // Anchored at the top left with an explicit width, rather than pinned to all four
        // edges: pinning would tie the content's height to whatever the panel happened to
        // be last time, so the fitting height would be measured against a frame that is
        // about to change. The window is then sized to the content, which is the direction
        // the dependency has to run.
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: Self.width),
            view.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            view.topAnchor.constraint(equalTo: background.topAnchor),
        ])
        let height = view.fittingSize.height
        view.heightAnchor.constraint(equalToConstant: height).isActive = true
        setContentSize(NSSize(width: Self.width, height: height))
    }

    private func build() {
        railViews = []
        detailViews = []
        footerViews = []
        selection = nil

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(
            top: Self.inset, left: Self.inset, bottom: Self.inset - 2, right: Self.inset
        )

        stack.addView(header(), in: .top)

        // **The strip comes first**, and the destinations after it. See
        // `PaletteContent.footer`: the list's length depends on which group is open, so
        // anything drawn below it moves as the pointer crosses the rail.
        if !content.footer.isEmpty {
            stack.addView(PaletteBackground.separator(width: Self.contentWidth), in: .top)
            stack.addView(footerBar(), in: .top)
        }

        // The rail and its detail column, or neither. A native desktop with no display
        // resolved has no destinations at all, and drawing an empty split there would be a
        // rail with nothing in it beside a pane with nothing in it.
        if !content.groups.isEmpty {
            stack.addView(PaletteBackground.separator(width: Self.contentWidth), in: .top)
            stack.addView(split(), in: .top)
        }

        let hint = NSTextField(labelWithString: "")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        hintLabel = hint
        stack.addView(hint, in: .top)

        install(stack)
        selectInitialRow()
        refreshHint()
    }

    /// The app icon, the window, and where it is.
    ///
    /// The title is **one line, truncated in the middle**. It wrapped to three lines
    /// before, on the argument that a terminal's title is a path whose *end* identifies it
    /// — which is true, and is exactly why the middle is what gives way. Head and tail both
    /// survive, and the header stops being the tallest thing in the panel.
    private func header() -> NSView {
        let titleLabel = NSTextField(labelWithString: content.title)
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .controlAccentColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.toolTip = content.title

        let subtitleLabel = NSTextField(labelWithString: content.subtitle)
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail

        let text = NSStackView(views: [titleLabel, subtitleLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2

        guard let icon = content.icon else { return text }

        let iconView = NSImageView(image: icon)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.widthAnchor.constraint(equalToConstant: 28).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let row = NSStackView(views: [iconView, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 9
        return row
    }

    /// The rail, a hairline, and the open group's list — one container with explicit
    /// constraints rather than a stack view, because the hairline has to span whichever of
    /// the two columns is taller.
    private func split() -> NSView {
        let container = NSView()

        let rail = NSStackView()
        rail.orientation = .vertical
        rail.alignment = .leading
        rail.spacing = 2
        rail.translatesAutoresizingMaskIntoConstraints = false
        for (index, group) in content.groups.enumerated() {
            var row = group
            // The chevron is the rail's own affordance; the children are drawn beside it,
            // not in a menu that opens, so the row carries no count either — the list is
            // right there to be counted.
            row.children = group.children
            let view = makeRow(row, width: Self.railWidth)
            view.onHover = { [weak self] hovered in self?.hoverRail(hovered, index: index) }
            view.onActivate = { [weak self] _ in self?.openRail(index, focusList: true) }
            railViews.append(view)
            rail.addView(view, in: .top)
        }

        let detail = NSStackView()
        detail.orientation = .vertical
        detail.alignment = .leading
        detail.spacing = 2
        detail.translatesAutoresizingMaskIntoConstraints = false
        detailStack = detail

        let hairline = NSBox()
        hairline.boxType = .separator
        hairline.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(rail)
        container.addSubview(hairline)
        container.addSubview(detail)
        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rail.topAnchor.constraint(equalTo: container.topAnchor),
            rail.widthAnchor.constraint(equalToConstant: Self.railWidth),

            hairline.leadingAnchor.constraint(equalTo: rail.trailingAnchor, constant: Self.columnGap),
            hairline.widthAnchor.constraint(equalToConstant: 1),
            hairline.topAnchor.constraint(equalTo: container.topAnchor),
            hairline.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            detail.leadingAnchor.constraint(equalTo: hairline.trailingAnchor, constant: Self.columnGap),
            detail.topAnchor.constraint(equalTo: container.topAnchor),
            detail.widthAnchor.constraint(equalToConstant: Self.detailWidth),

            // The container is as tall as its taller column, which is what lets the
            // hairline span the full height without knowing which that is.
            container.bottomAnchor.constraint(greaterThanOrEqualTo: rail.bottomAnchor),
            container.bottomAnchor.constraint(greaterThanOrEqualTo: detail.bottomAnchor),
            // **And never shorter than the longest list**, which is what stops the panel
            // resizing while it is up. It re-measured on every rail change before — six
            // desktops against two panes is a 100 pt difference — so merely crossing the
            // rail moved everything below the split. The strip sitting above the split
            // already protects it; reserving the height keeps the panel's own frame still
            // as well, so nothing a hand is aiming at moves. The cost is empty space under
            // a short list, which is the right way round.
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: reservedListHeight),
            container.widthAnchor.constraint(equalToConstant: Self.contentWidth),
        ])

        fillDetail()
        return container
    }

    /// Height of the longest group's list, so the split can reserve it once.
    ///
    /// Derived from the same constants the rows are built with — `PaletteRowView`'s 26 pt
    /// plus the detail stack's own 2 pt spacing — plus a line for the heading. Arithmetic
    /// rather than a trial layout because the alternative is building every list to measure
    /// it, and these two numbers are set right here.
    private var reservedListHeight: CGFloat {
        let rows = content.groups.map { ($0.children ?? []).count }.max() ?? 0
        guard rows > 0 else { return 0 }
        let heading: CGFloat = 17 + 2
        return heading + CGFloat(rows) * 28
    }

    /// Rebuild the detail column for the open group. Called on every rail change, so it
    /// tears down its own views rather than accumulating them.
    private func fillDetail() {
        guard let detailStack else { return }
        detailViews.forEach { $0.removeFromSuperview() }
        detailViews = []
        detailStack.views.forEach { detailStack.removeView($0) }

        guard content.groups.indices.contains(openGroup) else { return }
        let group = content.groups[openGroup]

        let label = NSTextField(labelWithString: group.listTitle ?? group.title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        detailStack.addView(label, in: .top)

        for row in group.children ?? [] {
            let view = makeRow(row, width: Self.detailWidth)
            view.onHover = { [weak self] hovered in self?.hoverList(hovered) }
            view.onActivate = { [weak self] activated in self?.activate(activated) }
            detailViews.append(view)
            detailStack.addView(view, in: .top)
        }
    }

    /// The control strip: the things that are not destinations, on **one line**.
    ///
    /// It took two lines briefly, because all four items with full labels wanted about
    /// 492 pt of a 450 pt strip and an over-full `NSStackView` does not wrap — it drew the
    /// segmented control straight over the word "Layout". One line is worth the words it
    /// costs, so the label beside the segments is gone: `Tabbed | Native` names itself, and
    /// the icon is the same `rectangle.split.3x1` the row carried anyway. Everything that
    /// is *pressed* keeps its label, because an icon whose only name is a tooltip is the bet
    /// that already failed for the pane-header buttons.
    private func footerBar() -> NSView {
        let bar = NSStackView()
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 6
        for row in content.footer {
            let view = PaletteRowView(row: row, style: .footer)
            view.onHover = { [weak self] hovered in self?.hoverList(hovered) }
            view.onActivate = { [weak self] activated in self?.activate(activated) }
            view.onSegmentSelected = { [weak self] chosen, index in self?.chooseSegment(chosen, index) }
            footerViews.append(view)
            bar.addView(view, in: .leading)
            // **Everything after a control is an action, and gets pushed to the trailing
            // edge**, so the strip reads as one thing you set on the left and three you
            // press on the right. A flexible spacer is only safe while the strip has slack
            // to give — over-full, an `NSStackView` draws its items over each other rather
            // than clipping, which is how the segmented control once landed on top of the
            // word "Layout". The minimum width keeps a visible break in that case, and the
            // panel's width is set so it cannot arise: 430 pt of items in 472.
            if row.segments != nil {
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 8).isActive = true
                bar.addView(spacer, in: .leading)
            }
        }
        bar.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        return bar
    }

    private func makeRow(_ row: PaletteRow, width: CGFloat) -> PaletteRowView {
        let view = PaletteRowView(row: row, style: .row)
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        return view
    }

    private func failureContent(_ reason: String) -> NSView {
        railViews = []
        detailViews = []
        footerViews = []
        selection = nil
        hintLabel = nil
        detailStack = nil

        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 18, weight: .regular)

        let title = NSTextField(labelWithString: "The window was not moved")
        title.font = .systemFont(ofSize: 13, weight: .semibold)

        let detail = NSTextField(labelWithString: reason)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byWordWrapping
        detail.maximumNumberOfLines = 6
        detail.preferredMaxLayoutWidth = Self.width - 70

        let hint = NSTextField(labelWithString: "esc or a click anywhere closes this")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor

        let text = NSStackView(views: [title, detail, hint])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4

        let row = NSStackView(views: [icon, text])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 10

        let stack = DismissOnClickStackView(views: [row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.onClick = { [weak self] in self?.hidePanel() }
        return stack
    }

    /// What the keyboard can actually do, **for the region it is in**.
    ///
    /// Derived, never asserted. It read `1…9 choose` unconditionally once, which was
    /// simply untrue — the digits belong to the detail list, and a display with five
    /// desktops offers five of them, one being the desktop already showing.
    private func refreshHint() {
        var parts: [String] = []
        let digits = detailViews.compactMap { $0.isEnabled ? $0.row.digit : nil }.sorted()
        if let first = digits.first, let last = digits.last {
            let contiguous = digits.count > 2 && digits.count == last - first + 1
            parts.append((contiguous ? "\(first)…\(last)" : digits.map(String.init).joined(separator: " ")) + " choose")
        }
        switch focus {
        case .rail: parts.append("↑↓ lists · → into the list")
        case .detail: parts.append(content.groups.count > 1 ? "↑↓ move · ← other lists" : "↑↓ move")
        case .footer: parts.append("←→ move")
        }
        if !content.footer.isEmpty { parts.append("⇥ \(focus == .footer ? "back" : "controls")") }
        parts.append("↩ activate")
        parts.append("esc close")
        hintLabel?.stringValue = parts.joined(separator: "  ·  ")
    }

    // MARK: - Selection

    private var focusedViews: [PaletteRowView] {
        switch focus {
        case .rail: return railViews
        case .detail: return detailViews
        case .footer: return footerViews
        }
    }

    private func selectInitialRow() {
        select(focusedViews.first { $0.isSelectable })
    }

    /// Two levels of highlight, and both are needed.
    ///
    /// The rail entry owning the visible list stays marked even when the keyboard is in
    /// that list — otherwise nothing on screen says which list you are looking at. It is
    /// marked *softly*, because a second full-accent row would claim two things are about
    /// to happen. Same three-level idea as the tab bar: the focused thing at full
    /// strength, the merely-current thing dimmed, everything else plain.
    private func refreshHighlight() {
        for (index, view) in railViews.enumerated() {
            view.isSelected = view === selection
            view.isCurrent = index == openGroup && view !== selection
        }
        for view in detailViews + footerViews {
            view.isSelected = view === selection
        }
    }

    private func select(_ view: PaletteRowView?) {
        selection = view
        refreshHighlight()
    }

    private func moveSelection(by delta: Int) {
        let rows = focusedViews.filter(\.isSelectable)
        guard !rows.isEmpty else { return }
        guard let current = selection, let position = rows.firstIndex(where: { $0 === current }) else {
            return select(delta > 0 ? rows.first : rows.last)
        }
        let next = position + delta
        // Nothing wraps here either, for the reason the directional actions do not: a jump
        // from the last row to the first reads as a misfire.
        guard rows.indices.contains(next) else { return }
        select(rows[next])
    }

    private func moveFocus(to region: Focus) {
        guard region != focus else { return }
        switch region {
        case .rail where railViews.isEmpty: return
        case .detail where detailViews.isEmpty: return
        case .footer where footerViews.isEmpty: return
        default: break
        }
        focus = region
        if region == .rail, railViews.indices.contains(openGroup) {
            // Land on the list you are already looking at, not on the first entry.
            select(railViews[openGroup])
        } else {
            selectInitialRow()
        }
        refreshHint()
    }

    // MARK: - The rail

    /// Hovering a rail entry swaps the list beside it, the way hovering a menu item opens
    /// its submenu. Safe in a way it was not with a child window: there is no gap and no
    /// window edge between the rail and the list, so the pointer travelling from one to the
    /// other cannot land on bare desktop and lose the hover.
    private func hoverRail(_ view: PaletteRowView, index: Int) {
        guard view.isEnabled else { return }
        openRail(index, focusList: false)
        focus = .rail
        select(view)
        refreshHint()
    }

    private func openRail(_ index: Int, focusList: Bool) {
        guard content.groups.indices.contains(index) else { return }
        if openGroup != index {
            openGroup = index
            fillDetail()
            // Nothing re-measures. The split reserves the longest list's height, so
            // swapping a six-row list for a two-row one leaves the panel exactly where it
            // is — see the constraint in `split()`.
        }
        if focusList {
            focus = .detail
            selectInitialRow()
        }
        refreshHighlight()
        refreshHint()
    }

    // MARK: - Activation

    private func hoverList(_ view: PaletteRowView) {
        guard view.isSelectable else { return select(nil) }
        focus = detailViews.contains(where: { $0 === view }) ? .detail : .footer
        select(view)
        refreshHint()
    }

    /// Hides *first*, then runs the row's action.
    ///
    /// The order is load-bearing for a desktop move: `WindowSpaceMover.safeGrabPoint`
    /// refuses any candidate point covered by one of our own panels
    /// (`TabController.isCoveredByOurPanels`), and a palette over the title bar of exactly
    /// the window that is about to be grabbed would refuse it. The action itself defers to
    /// the next runloop turn — see `AppDelegate` — so the panel is off screen before the
    /// hit-test runs.
    private func activate(_ view: PaletteRowView) {
        // A button-strip row has no action of its own — only its segments do, and they
        // arrive through `chooseSegment`. A click on the row around them is a miss.
        guard view.isEnabled, view.row.segments == nil else { return }
        hidePanel()
        view.row.action()
    }

    /// Picking a state dismisses, like every other row: the palette is a decision, not a
    /// settings window left open beside the work.
    private func chooseSegment(_ view: PaletteRowView, _ index: Int) {
        guard let segments = view.row.segments, view.isEnabled else { return }
        hidePanel()
        segments.onSelect(index)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // esc
            hidePanel()
        case 48: // ⇥ — cycles the regions, which is the only way to reach the footer
            let forward = !event.modifierFlags.contains(.shift)
            // Reading order, so `⇥` walks the panel the way the eye does — and from the
            // list, which is where the panel opens, one press reaches the strip.
            let order: [Focus] = [.footer, .rail, .detail]
            guard let at = order.firstIndex(of: focus) else { return }
            for step in 1...order.count {
                let candidate = order[(at + (forward ? step : order.count - step)) % order.count]
                let before = focus
                moveFocus(to: candidate)
                if focus != before { return }
            }
        case 124: // →
            if focus == .rail { moveFocus(to: .detail) }
        case 123: // ←
            if focus == .detail { moveFocus(to: .rail) }
        case 126: // ↑
            if focus == .footer { moveFocus(to: .detail) } else { moveSelection(by: -1) }
        case 125: // ↓
            moveSelection(by: 1)
        case 36, 76: // ↩ / ⌤
            guard let selection else { return }
            if focus == .rail {
                guard let index = railViews.firstIndex(where: { $0 === selection }) else { return }
                openRail(index, focusList: true)
            } else {
                activate(selection)
            }
        default:
            guard let digit = Int(event.charactersIgnoringModifiers ?? ""), digit > 0 else { return }
            // The digits belong to the detail list wherever the focus is. Only one list is
            // ever on screen, which is what makes that unambiguous — and it means a digit
            // works without first having to be in the right region.
            guard let view = detailViews.first(where: { $0.row.digit == digit && $0.isEnabled }) else { return }
            activate(view)
        }
    }

    // MARK: - Dismissal

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            guard let self else { return }
            // `NSEvent.mouseLocation` is AppKit coordinates, and so is `frame` — no
            // conversion, unlike anything that comes from a `CGEvent`.
            guard !frame.contains(NSEvent.mouseLocation) else { return }
            hidePanel()
        }
    }

    private func removeOutsideClickMonitor() {
        guard let outsideClickMonitor else { return }
        NSEvent.removeMonitor(outsideClickMonitor)
        self.outsideClickMonitor = nil
    }
}

extension ActionPalettePanel: NSWindowDelegate {
    func windowDidResignKey(_ notification: Notification) {
        hidePanel()
    }
}

/// The rounded translucent backdrop.
enum PaletteBackground {
    static func separator(width: CGFloat) -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: width).isActive = true
        return line
    }
}

/// The failure view's backdrop, so a click anywhere on it dismisses.
private final class DismissOnClickStackView: NSStackView {
    var onClick: (() -> Void)?

    /// The whole message is the target, labels included — see `PaletteRowView.hitTest`.
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// One row. A custom view rather than a borderless `NSButton` because a row is a
/// full-width composite — leading glyph, title, dimmed trailing reason, and either a
/// checkmark, a digit or a chevron — and because the hover highlight has to be driven by a
/// tracking area of our own; see `isSelected`.
final class PaletteRowView: NSView {
    /// A full-width row, or an item in the footer strip that is only as wide as it needs
    /// to be. The footer's items are pressed rather than scanned, so they hug their content
    /// and carry no trailing column.
    enum Style {
        case row
        case footer
    }

    let row: PaletteRow
    let style: Style
    var onHover: ((PaletteRowView) -> Void)?
    var onActivate: ((PaletteRowView) -> Void)?
    /// A segment was clicked. Separate from `onActivate` because it carries which one.
    var onSegmentSelected: ((PaletteRowView, Int) -> Void)?

    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            needsDisplay = true
            applyTextColours()
        }
    }

    /// The rail entry whose list is showing, while the keyboard is somewhere else. Marked,
    /// but not as strongly as the focused row — see `refreshHighlight`.
    var isCurrent = false {
        didSet {
            guard isCurrent != oldValue else { return }
            needsDisplay = true
        }
    }

    var isEnabled: Bool { row.isEnabled }

    /// Whether the row itself can take the cursor.
    ///
    /// A button-strip row cannot. Highlighting the whole row implied the row was the thing
    /// you were about to press, when the only two things you can press are the segments —
    /// so the strip is where the interaction lives and the row around it is inert: no
    /// hover fill, skipped by the arrow keys, and a click on its background does nothing.
    var isSelectable: Bool { row.isEnabled && row.segments == nil }

    private let icon = NSImageView()
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let trailingLabel: NSTextField
    private var strip: NSSegmentedControl?

    init(row: PaletteRow, style: Style) {
        self.row = row
        self.style = style
        titleLabel = NSTextField(labelWithString: row.title)
        detailLabel = NSTextField(labelWithString: row.detail ?? "")
        // A digit badge is a promise that the key works, so a disabled row does not get
        // one. `›` marks a rail entry, `✓` the current state.
        let accessory: String
        if row.children != nil {
            accessory = "›"
        } else if row.isChecked {
            accessory = "✓"
        } else if row.isEnabled, let digit = row.digit {
            accessory = String(digit)
        } else {
            accessory = ""
        }
        trailingLabel = NSTextField(labelWithString: accessory)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = row.help

        icon.image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.font = .systemFont(ofSize: style == .footer ? 12.5 : 13)
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.alignment = .right
        // The reason is the part that gives way: a row's own title must never be the thing
        // that gets cut.
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        trailingLabel.alignment = .right
        trailingLabel.setContentHuggingPriority(.required, for: .horizontal)

        // A titleless item — the layout control, which is named by its own segments — gets
        // no label view at all rather than an empty one. An empty label still takes a
        // spacing gap from the stack, and on a strip measured to the point it fits, 6 pt of
        // nothing is 6 pt.
        var views: [NSView] = row.title.isEmpty ? [icon] : [icon, titleLabel]
        if style == .row { views.append(detailLabel) }
        if let segments = row.segments {
            let control = NSSegmentedControl(
                labels: segments.labels,
                trackingMode: .selectOne,
                target: self,
                action: #selector(segmentChanged(_:))
            )
            control.controlSize = .small
            control.segmentDistribution = .fillEqually
            control.selectedSegment = segments.selected
            control.isEnabled = row.isEnabled
            control.setContentHuggingPriority(.required, for: .horizontal)
            strip = control
            views.append(control)
        } else if style == .row {
            views.append(trailingLabel)
        }

        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = style == .footer ? 6 : 8
        stack.edgeInsets = NSEdgeInsets(
            top: 0, left: style == .footer ? 7 : 8, bottom: 0, right: style == .footer ? 7 : 8
        )
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            // A strip is taller than a line of text, and squeezing it into 26 clips its
            // focus ring against the row above.
            heightAnchor.constraint(equalToConstant: row.segments == nil ? 26 : 30),
            icon.widthAnchor.constraint(equalToConstant: 16),
        ])
        if row.segments == nil, style == .row {
            trailingLabel.widthAnchor.constraint(equalToConstant: 12).isActive = true
        }
        applyTextColours()
    }

    @objc private func segmentChanged(_ sender: NSSegmentedControl) {
        onSegmentSelected?(self, sender.selectedSegment)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func applyTextColours() {
        guard row.isEnabled else {
            titleLabel.textColor = .tertiaryLabelColor
            detailLabel.textColor = .tertiaryLabelColor
            trailingLabel.textColor = .tertiaryLabelColor
            icon.contentTintColor = .tertiaryLabelColor
            return
        }
        titleLabel.textColor = isSelected ? .selectedMenuItemTextColor : .labelColor
        detailLabel.textColor = isSelected ? .selectedMenuItemTextColor : .secondaryLabelColor
        trailingLabel.textColor = isSelected ? .selectedMenuItemTextColor : .tertiaryLabelColor
        // The one glyph that keeps a colour of its own: a destructive action should read as
        // one before it is hovered, and tinting the whole row red would be a new style for
        // a single item.
        if row.symbol == "xmark", !isSelected {
            icon.contentTintColor = .systemRed
        } else {
            icon.contentTintColor = isSelected ? .selectedMenuItemTextColor : .labelColor
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // `isSelectable`, not `isSelected` alone: a strip row must never wear the fill even
        // if some future caller selects it.
        if isSelected, isSelectable {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            return
        }
        guard isCurrent else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.20).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // `.activeAlways` rather than `.activeInKeyWindow`: the palette is a
        // `.nonactivatingPanel` in an agent, and hover paint that depends on key status is
        // exactly the class of thing that turns out not to fire.
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?(self)
        setCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        setCursor()
    }

    /// The whole row is one click target. Without this the labels inside take the hit,
    /// `mouseDown` is never claimed here, and AppKit then has nowhere to send the matching
    /// `mouseUp` — a row that highlights and does nothing.
    ///
    /// The one exception is a button strip, which has to get its own clicks — its whole
    /// point is that you press *a segment* and not the row.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let strip, strip.frame.contains(convert(local, to: strip.superview)) {
            return super.hitTest(point)
        }
        return self
    }

    /// Claims the press so the `mouseUp` comes back to this view. Acting on the up rather
    /// than the down is what lets a press that drifts off the row be abandoned, as
    /// everywhere else in AppKit.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard row.isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onActivate?(self)
    }

    /// Set directly, every time. Cursor management is arbitrated for the *active*
    /// application, and while the palette does take key status it is a
    /// `.nonactivatingPanel` in an agent — so `cursorUpdate` and `addCursorRect` fire
    /// unreliably and the app underneath re-asserts its own cursor as the pointer moves.
    /// The same trap `ColumnDividerView` documents.
    private func setCursor() {
        NSCursor.arrow.set()
    }
}
