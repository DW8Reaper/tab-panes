import AppKit
import TabPanesCore

/// The way out when the displays never settle.
///
/// Auto-resume handles every ordinary wake, unlock and replug, so this appears
/// only after `SuspensionGate.restorePromptDelay` of waiting. There is deliberately
/// no timeout that resumes on its own — a dock that never comes back must not be
/// able to scramble the layout by itself — which makes this button the override,
/// and the reason the user can never be left stuck with the app paused.
final class RestorePromptPanel: OverlayPanel {
    var onRestore: (() -> Void)?

    private let messageLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    init() {
        super.init(
            level: PanelLevel.restorePrompt,
            contentRect: CGRect(x: 0, y: 0, width: 380, height: 118),
            hasShadow: true,
            // The button has to be clickable while another app is frontmost, and a
            // borderless panel refuses key status by default. `.nonactivatingPanel`
            // means taking it does not activate us.
            acceptsKey: true
        )
        contentView = buildContentView()
    }

    private func buildContentView() -> NSView {
        // The palette's plate: the two are one family of momentary panels.
        let background = NSVisualEffectView().styledAsBackdrop(.hudWindow, cornerRadius: 12)

        let icon = NSImageView(image: NSImage(systemSymbolName: "pause.rectangle", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 20, weight: .regular)

        messageLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        messageLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.stringValue = "Nothing is being moved while the displays are unsettled."
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.maximumNumberOfLines = 2
        detailLabel.preferredMaxLayoutWidth = 300
        // The message is a summary of unbounded length; the panel's width is fixed,
        // so let both labels be squeezed rather than fight the frame.
        for label in [messageLabel, detailLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        let button = NSButton(title: "Restore layout", target: self, action: #selector(restore))
        button.bezelStyle = .rounded
        button.controlSize = .regular

        let text = NSStackView(views: [messageLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2

        let top = NSStackView(views: [icon, text])
        top.orientation = .horizontal
        top.alignment = .top
        top.spacing = 10

        let buttonRow = NSStackView(views: [NSView(), button])
        buttonRow.orientation = .horizontal

        let stack = NSStackView(views: [top, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
        return background
    }

    /// - Parameter message: the suspension summary, so the panel says the same
    ///   thing the status menu does.
    func show(message: String) {
        messageLabel.stringValue = message
        // Already up: the message is refreshed every second so its elapsed count
        // stays honest, and re-ordering the panel on each of those would be a
        // window-server round trip per second for no visible change.
        guard !isVisible else { return }
        // The main display is the one that is certainly present; on a wake where a
        // second display never returned, anchoring to it would put the only way out
        // of the paused state on a screen that does not exist.
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = frame.size
        setFrameOrigin(CGPoint(
            x: (screen.visibleFrame.midX - size.width / 2).rounded(),
            y: (screen.visibleFrame.maxY - size.height - 24).rounded()
        ))
        // Not `orderFront`: we are never the active application, and an inactive
        // app's `orderFront` is ignored.
        orderFrontRegardless()
    }

    func hidePanel() {
        guard isVisible else { return }
        orderOut(nil)
    }

    @objc private func restore() {
        hidePanel()
        onRestore?()
    }
}
