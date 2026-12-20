import AppKit
import TabPanesCore

/// Our own tooltip for the pane header's buttons.
///
/// **Why not `NSView.addToolTip`.** The header buttons were registered with it from the
/// day they landed, and the tooltips never appeared. The reason is the one
/// `ColumnDividerView` already records for the cursor: we are an `LSUIElement` agent
/// showing a `.nonactivatingPanel`, so we are never the *active* application, and AppKit
/// arbitrates tooltip display for the active app the same way it arbitrates the cursor.
/// A service we cannot be sure of is not a good place to put the only label these four
/// glyphs have — nothing else on screen says what they do.
///
/// So this is a panel we own and place ourselves, and it does not depend on which app is
/// active. It is deliberately small and stupid: one label, shown on a timer, hidden by
/// anything at all.
///
/// **It never takes a click** (`ignoresMouseEvents`). It is drawn a few points from the
/// button that summoned it, which is exactly where the user is about to press, so
/// swallowing a click would break the button it is describing.
///
/// One instance for the whole app, because only one tooltip can ever be up: the pointer
/// is in one place, and every header on every display goes through here.
final class HeaderTooltipPanel: OverlayPanel {
    static let shared = HeaderTooltipPanel()

    /// How long the pointer must rest on a button. Shorter than the system's ~1 s: these
    /// are 16 pt glyphs whose whole problem is that they need explaining, so waiting is
    /// the wrong trade — but long enough that crossing the group on the way to a tab does
    /// not flash four of them.
    static let delay: TimeInterval = 0.5

    private let label = NSTextField(labelWithString: "")
    private let pending = Debouncer()

    private init() {
        // The whole point: it appears under the pointer and must not intercept anything.
        super.init(
            level: PanelLevel.headerTooltip,
            contentRect: CGRect(x: 0, y: 0, width: 10, height: 10),
            hasShadow: true,
            clickThrough: true
        )

        // `.toolTip` is the material the system's own tooltips use, so this reads as one
        // rather than as a small window that happens to have text in it.
        let background = NSVisualEffectView().styledAsBackdrop(.toolTip, cornerRadius: 5)

        // The system tooltip font, for the same reason as the material.
        label.font = .toolTipsFont(ofSize: 0)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: background.topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -3),
        ])
        contentView = background
    }


    /// Arm the tooltip for a button. Replaces any pending or visible one, so moving along
    /// the group re-times rather than stacking.
    /// - Parameter anchor: the button's rect **in screen coordinates**.
    func schedule(text: String, anchor: CGRect) {
        cancel()
        pending.schedule(after: Self.delay) { [weak self] in
            self?.present(text: text, anchor: anchor)
        }
    }

    /// Cancel a pending tooltip and hide a visible one. Safe to call when neither applies,
    /// which is what lets every exit path call it without checking.
    func cancel() {
        pending.cancel()
        guard isVisible else { return }
        orderOut(nil)
    }

    private func present(text: String, anchor: CGRect) {
        label.stringValue = text
        let size = CGSize(
            width: label.fittingSize.width + 12,
            height: label.fittingSize.height + 6
        )
        setContentSize(size)

        // Below the button, centred on it. Below rather than above because a pane header
        // is at the *top* of its pane, so above is where the display edge or the previous
        // row's window is, and below is the pane's own content.
        var origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height - 5)
        if let visible = NSScreen.screens.first(where: { $0.frame.intersects(anchor) })?.visibleFrame {
            // Flip above only if there is genuinely no room below, then clamp — the same
            // order `ActionPalettePanel.positionNearPointer` uses.
            if origin.y < visible.minY { origin.y = anchor.maxY + 5 }
            origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - size.width))
            origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
        }
        setFrameOrigin(CGPoint(x: origin.x.rounded(), y: origin.y.rounded()))
        // Not `orderFront`: an inactive app's `orderFront` is ignored, and we are never
        // the active app. The same trap the palette and onboarding both document.
        orderFrontRegardless()
    }
}
