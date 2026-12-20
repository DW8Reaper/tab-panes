import AppKit
import TabPanesCore

/// A monospaced, read-only text window showing a **snapshot**, with Refresh and
/// Copy all.
///
/// Used for the diagnostics panel and the live model inspector. Both are
/// debugging surfaces for behaviour that can only be observed against the real
/// desktop, so plain text that can be copied into a bug report beats a UI.
///
/// **It used to re-sample on a one-second timer, and that is gone.** Replacing a few
/// thousand lines under the reader flashed, moved the scroller and dropped a selection
/// halfway through being dragged — the window was worst at the one thing it exists
/// for, copying text into a bug report. Pausing the timer on the first scroll was
/// tried next and behaved badly in practice: whether an update was about to land was
/// something the user had to keep track of. So the text simply holds still. Pressing
/// **Refresh** is a small price, and the log the text is drawn from keeps accumulating
/// regardless, so nothing is missed by waiting.
final class TextWindowController: NSObject, NSWindowDelegate {
    private let windowTitle: String
    private let size: CGSize
    private let provider: () -> String

    private var window: NSWindow?
    private var textView: NSTextView?
    private var takenLabel: NSTextField?

    init(title: String, size: CGSize, provider: @escaping () -> String) {
        self.windowTitle = title
        self.size = size
        self.provider = provider
        super.init()
    }

    func show() {
        if window == nil { build() }
        window?.presentFromAgent()
        // Re-sampled on every open: a window brought forward should not be showing a
        // snapshot from whenever it was last looked at.
        render(keepingPosition: false)
    }

    private func build() {
        let window = NSWindow.agentWindow(
            title: windowTitle,
            size: size,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            delegate: self
        )

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = CGSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.autoresizingMask = [.width]
        scrollView.documentView = textView

        // Says out loud that this is a snapshot, so a stale number is never read as a
        // live one.
        let taken = NSTextField(labelWithString: "")
        taken.font = .systemFont(ofSize: 11)
        taken.textColor = .secondaryLabelColor

        let refresh = NSButton(title: "Refresh", target: self, action: #selector(refreshNow))
        refresh.bezelStyle = .rounded
        refresh.keyEquivalent = "r"
        refresh.keyEquivalentModifierMask = [.command]
        let copy = NSButton(title: "Copy all", target: self, action: #selector(copyAll))
        copy.bezelStyle = .rounded

        let bar = NSStackView(views: [taken, NSView(), refresh, copy])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 8, right: 10)
        bar.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(scrollView)
        container.addSubview(bar)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.topAnchor.constraint(equalTo: scrollView.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        window.contentView = container
        self.window = window
        self.textView = textView
        takenLabel = taken
    }

    /// - Parameter keepingPosition: true for Refresh, which must not throw the reader
    ///   back to the top of a few thousand lines.
    private func render(keepingPosition: Bool) {
        guard let textView else { return }
        let scrollView = textView.enclosingScrollView
        let clip = scrollView?.contentView
        let previousOrigin = clip?.bounds.origin ?? .zero
        let selection = textView.selectedRanges

        textView.string = provider()

        // **Lay out before restoring the scroll, or the tail of the text goes missing.**
        // A text view lays out lazily, so straight after the write its frame is still
        // the *old* text's height. Scrolling to the previous origin then clamps against
        // that stale height and the scroller reflects it, which is exactly the observed
        // bug: the scrollbar jumps up slightly and the last dozen or so lines are not
        // drawn until something else forces layout. `ensureLayout` + `sizeToFit` grow
        // the frame first so both the clamp and the scroller see the real document.
        //
        // TextKit 2 is asked first on purpose: merely *reading* `layoutManager` on a
        // TextKit 2 view drops it into TextKit 1 compatibility mode.
        if let layoutManager = textView.textLayoutManager {
            layoutManager.ensureLayout(for: layoutManager.documentRange)
        } else if let container = textView.textContainer, let layoutManager = textView.layoutManager {
            layoutManager.ensureLayout(for: container)
        }
        textView.sizeToFit()

        // Ranges that no longer fit the shorter text would raise; drop those.
        let length = textView.string.utf16.count
        textView.selectedRanges = selection.filter { NSMaxRange($0.rangeValue) <= length }

        if let scrollView, let clip {
            let origin: CGPoint
            if keepingPosition {
                // Clamped against the *new* document, so a refresh that shortened the
                // text lands somewhere real rather than past the end.
                let maxY = max(0, textView.frame.height - clip.bounds.height)
                let maxX = max(0, textView.frame.width - clip.bounds.width)
                origin = CGPoint(
                    x: min(max(previousOrigin.x, 0), maxX),
                    y: min(max(previousOrigin.y, 0), maxY)
                )
            } else {
                origin = .zero
            }
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
        textView.needsDisplay = true

        takenLabel?.stringValue = "Snapshot taken \(Self.timeFormatter.string(from: Date()))"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    @objc private func refreshNow() {
        render(keepingPosition: true)
    }

    /// The whole text, for the bug report this window exists to feed. Selecting a few
    /// thousand lines by hand was the worst part of doing this manually.
    @objc private func copyAll() {
        guard let textView else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(textView.string, forType: .string)
    }
}
