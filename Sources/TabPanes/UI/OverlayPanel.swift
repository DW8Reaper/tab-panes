import AppKit
import TabPanesCore

/// The base of every panel this app draws over other apps' windows: tab bars,
/// dividers, empty-pane placeholders, drop zones, the palette, the restore prompt and
/// the header tooltip.
///
/// They all need the same dozen settings, and the one that has bitten is in here once
/// instead of seven times: **`.transient`, never `.stationary`.** AppKit defines them as
///   stationary — "Unaffected by exposé. Stays visible and stationary, like desktop window."
///   transient  — "Floats in spaces, hidden by exposé."
/// `.stationary` was therefore an explicit opt-out of Mission Control, which is why the
/// tab bars were once drawn across its desktop-preview strip. Lowering the window level
/// does nothing for this — the flag wins, not the level. `.canJoinAllSpaces` is in the
/// other group (which spaces it joins) and is unaffected: transient still floats across
/// every space, which is what lets one panel per display serve them all.
///
/// What varies is passed in: the level (see `PanelLevel` — the ordering between these
/// panels is a set of decisions, not a detail), whether it casts a shadow, whether it is
/// click-through, and whether it may become key.
class OverlayPanel: NSPanel {
    private let acceptsKey: Bool

    /// - Parameters:
    ///   - clickThrough: `ignoresMouseEvents` — for panels that only *show* something
    ///     (a placeholder, a drop zone, a tooltip), whose clicks belong to whatever is
    ///     behind them.
    ///   - acceptsKey: refusing key status does not refuse clicks — the tab bars and
    ///     dividers take them without ever becoming key. Only the palette and the restore prompt, which take keystrokes or a
    ///     default button while another app is frontmost. `.nonactivatingPanel` means
    ///     becoming key does not activate us — the palette activates explicitly.
    init(
        level: NSWindow.Level,
        contentRect: CGRect = .zero,
        hasShadow: Bool,
        clickThrough: Bool = false,
        acceptsKey: Bool = false
    ) {
        self.acceptsKey = acceptsKey
        // `.borderless` is the empty mask, so this is the same for every panel whether
        // it was spelled with it or not.
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenNone]
        backgroundColor = .clear
        isOpaque = false
        self.hasShadow = hasShadow
        ignoresMouseEvents = clickThrough
        // Desktop furniture and transient UI, not something Mission Control animates.
        animationBehavior = .none
    }

    /// Directly above `windowID` — another app's window, which the window server
    /// honours — or, with no anchor, at the back of this panel's level. Re-asserted on
    /// every pass: activating an app brings all its windows forward over ours.
    func restack(above windowID: WindowID?) {
        if let windowID {
            order(.above, relativeTo: Int(windowID))
        } else {
            order(.below, relativeTo: 0)
        }
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
}

extension NSVisualEffectView {
    /// The frosted, rounded plate our panels draw on: always active (we are never the
    /// active app, and an inactive-state material goes flat grey), blending with what
    /// is behind the window.
    ///
    /// Materials in use: `.hudWindow` for the palette and the restore prompt, which are
    /// one family; `.toolTip` for the header tooltip; `.titlebar` for the tab headers.
    @discardableResult
    func styledAsBackdrop(_ material: Material, cornerRadius: CGFloat) -> Self {
        self.material = material
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true
        return self
    }
}
