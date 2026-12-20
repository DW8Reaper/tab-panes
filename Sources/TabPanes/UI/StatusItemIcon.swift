import AppKit

/// The status-item glyph. **One mark, always, plus paused.**
///
/// Two rounds of trying to make this say something about the current desktop, both
/// abandoned, and the reasoning is worth keeping so it is not tried a third time:
///
/// 1. It switched on the column count — `rectangle`, `rectangle.split.2x1`,
///    `rectangle.split.3x1`. Recursion made that wrong: no single glyph describes a
///    column split into rows, and the number shown was only the *top level*.
/// 2. It switched on the mode, native versus tabbed. That cannot work either, and
///    the reason is a platform limit: **macOS mirrors one `NSStatusItem` onto every
///    display's menu bar**, so there is a single image for all of them. With one
///    display native and another tabbed, whatever it shows is wrong somewhere.
///    Pointing it at the display owning the menu bar was tried and did not track on
///    the live desktop either.
///
/// So the icon identifies the app and nothing more, which is the one thing it can say
/// truthfully on every menu bar at once. Where the *state* of a desktop is wanted, the
/// tooltip and the menu header give it and **name the display they mean**, so neither
/// can mislead.
///
/// `tabbed` is drawn rather than picked from SF Symbols because nothing in the set
/// says "tab strip with one tab active": the near misses are a split rectangle
/// (which is the column count again) or a solid header bar (which loses the tabs).
/// It is built to `macwindow`'s metrics — same canvas, same stroke weight, same
/// corner radius — which is what keeps it the same size as `paused` beside it.
enum StatusItemIcon {
    /// A window with a tab strip, the first tab active. The app's mark.
    static let tabbed: NSImage = {
        let image = NSImage(size: canvas, flipped: false) { _ in
            draw()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Tabbed layout"
        return image
    }()

    /// Paused outranks it. This one *is* safe to switch on, because a suspension is
    /// app-wide rather than per desktop — there is no display it could be wrong for,
    /// which is exactly what native-versus-tabbed could not manage.
    static var paused: NSImage? {
        NSImage(systemSymbolName: "pause.rectangle", accessibilityDescription: "Paused")
    }

    // MARK: - Drawing

    /// `NSImage(systemSymbolName: "macwindow")` reports 18×14 unconfigured, and the
    /// status item scales whatever it is given. Matching it exactly is what keeps the
    /// two states the same size.
    private static let canvas = CGSize(width: 18, height: 14)

    private static func draw() {
        NSColor.black.set()

        // The window. Stroked, not filled, so it reads as a frame at 16 pt the way
        // `macwindow` does — and inset to the same margin `macwindow` leaves inside
        // its 18×14 box, measured off a render rather than guessed. Switching a
        // desktop's mode swaps the icon, so a mismatch here would read as the icon
        // twitching every time you change desktop.
        let frame = CGRect(x: 1.8, y: 1.6, width: canvas.width - 3.6, height: canvas.height - 3.2)
        let outline = NSBezierPath(roundedRect: frame, xRadius: 2.4, yRadius: 2.4)
        outline.lineWidth = 1.3
        outline.stroke()

        // Two tabs across the top of the interior. Two, not three: at menu-bar size a
        // third tab collapses into a dot and the strip stops reading as tabs at all —
        // checked by rendering it, not assumed.
        let inset = outline.lineWidth / 2 + 1.0
        let left = frame.minX + inset
        let right = frame.maxX - inset
        let height: CGFloat = 3.4
        let gap: CGFloat = 0.9
        let width = (right - left - gap) / 2
        for index in 0..<2 {
            let tab = CGRect(
                x: left + (width + gap) * CGFloat(index),
                y: frame.maxY - inset - height,
                width: width,
                height: height
            )
            let path = NSBezierPath(roundedRect: tab, xRadius: 0.9, yRadius: 0.9)
            if index == 0 {
                // The active tab, solid — the one thing the tab bar always says.
                path.fill()
            } else {
                path.lineWidth = 0.9
                path.stroke()
            }
        }
    }
}
