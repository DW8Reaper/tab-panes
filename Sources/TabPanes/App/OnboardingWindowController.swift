import AppKit
import TabPanesCore
import TabPanesPlatform

/// First-run setup.
///
/// One hard requirement (Accessibility) and one recommendation, the Mission Control
/// "Switch to Desktop N" shortcuts that desktop switching and window moves post — plus the
/// offer to open at login. Notably absent: Screen Recording — window titles
/// come from the Accessibility API, so this app never needs to see your screen.
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    var onRequestPermission: (() -> Void)?
    var onDismiss: (() -> Void)?

    private var window: NSWindow?
    private var statusLabel: NSTextField?
    private var grantButton: NSButton?
    private var recommendationsLabel: NSTextField?
    private var loginItemControl: LoginItemControl?
    private let refreshPoll = RepeatingTask()

    func show() {
        if window == nil { build() }
        window?.center()
        // An agent putting up its first-run window is never the active app yet, and this
        // window exists to have one button pressed — see `presentFromAgent`.
        window?.presentFromAgent()
        refresh()
        refreshPoll.start(every: 1.0) { [weak self] in
            self?.refresh()
            return true
        }
    }

    func permissionGranted() {
        refresh()
    }

    private func build() {
        let window = NSWindow.agentWindow(
            title: "TabPanes Setup",
            // Tall enough for the worst case measured offscreen: untrusted, with both grant
            // hints, and no desktop shortcuts bound (549 pt of content on macOS 27.3).
            size: CGSize(width: 520, height: 560),
            styleMask: [.titled, .closable],
            delegate: self
        )
        // Above our own furniture, so a tab bar or a divider can never cover the one
        // instruction the app cannot work without — see `PanelLevel.onboarding` for why
        // it is a step above `.floating` rather than level with it. Set here rather than
        // in `show()`, so the window is never ordered in at `.normal` and then lifted.
        window.level = PanelLevel.onboarding
        window.contentView = stepsView()
        self.window = window
    }

    // MARK: - The steps

    private func stepsView() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addView(label("TabPanes", font: .systemFont(ofSize: 20, weight: .semibold)), in: .top)
        stack.addView(label(
            "Columns and tab bars on top of your real Mission Control Spaces. "
                + "Each Space keeps its own layout; nothing is replaced.",
            font: .systemFont(ofSize: 12),
            wraps: true
        ), in: .top)

        stack.addView(separator(), in: .top)
        stack.addView(label("Required", font: .systemFont(ofSize: 13, weight: .semibold)), in: .top)

        let status = label("Checking…", font: .systemFont(ofSize: 12), wraps: true)
        statusLabel = status
        stack.addView(status, in: .top)

        let button = NSButton(title: "Grant Accessibility Access…", target: self, action: #selector(grant))
        button.bezelStyle = .rounded
        grantButton = button
        stack.addView(button, in: .top)

        stack.addView(separator(), in: .top)
        stack.addView(label("Recommended", font: .systemFont(ofSize: 13, weight: .semibold)), in: .top)

        let recommendations = label("", font: .systemFont(ofSize: 12), wraps: true)
        recommendationsLabel = recommendations
        stack.addView(recommendations, in: .top)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let keyboardSettings = NSButton(title: "Open Keyboard Shortcuts", target: self, action: #selector(openKeyboardSettings))
        keyboardSettings.bezelStyle = .rounded
        buttons.addView(keyboardSettings, in: .leading)
        stack.addView(buttons, in: .top)

        // Offered here, defaulting off, because first run is when someone decides whether
        // this is part of their desktop — and the same control as Settings, so the two
        // never disagree about what it means.
        let loginItem = LoginItemControl(noteWidth: 460)
        loginItemControl = loginItem
        stack.addView(loginItem, in: .top)

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
        ])
        return content
    }

    private func refresh() {
        let trusted = AXBridge.isTrusted
        statusLabel?.attributedStringValue = trusted
            ? markedSteps(["✓ Accessibility access granted. Windows can be arranged and raised."])
            : markedSteps(["✗ Accessibility access is required to read window titles, move windows and raise them.",
                           "Turn on TabPanes in \(AccessibilityPane.current())."]
                + AccessibilityPane.currentGrantHints())
        grantButton?.isHidden = trusted
        if trusted { window?.level = PanelLevel.onboarding }

        var recommendations: [String] = []
        let bound = SpaceSwitcher.enabledDesktopShortcuts().sorted()
        if bound.isEmpty {
            recommendations.append("• Enable “Switch to Desktop 1…N” in Keyboard → Keyboard Shortcuts → Mission Control.\n"
                + "   Desktop switching can step there instead, but moving a window to another\n"
                + "   desktop needs the target desktop's own number shortcut.")
        } else {
            recommendations.append("✓ “Switch to Desktop N” is enabled for desktop\(bound.count == 1 ? "" : "s") "
                + bound.map(String.init).joined(separator: ", ")
                + " — a window can be moved to those.")
        }
        // Nothing here asks the user to change a system-wide accessibility setting.
        // Onboarding recommends only what this app actually needs — the Mission
        // Control shortcuts it drives — and absorbs the cost of everything else.
        recommendationsLabel?.stringValue = recommendations.joined(separator: "\n\n")
        loginItemControl?.refresh()
    }

    /// The first line carries the ✓/✗ mark; every later line is a step under it. Indented
    /// with a paragraph style, not leading spaces: spaces indent only a paragraph's first
    /// row, so a step that wrapped fell back to the margin — which the grant hints, two
    /// lines each at this width, made impossible to miss (rendered offscreen 2026-12-19).
    private func markedSteps(_ lines: [String]) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12)
        let indent = ("✗ " as NSString).size(withAttributes: [.font: font]).width
        let result = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = index == 0 ? 0 : indent
            style.headIndent = indent
            style.paragraphSpacing = 3
            result.append(NSAttributedString(
                string: line + (index == lines.count - 1 ? "" : "\n"),
                attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
            ))
        }
        return result
    }

    private func label(_ text: String, font: NSFont, wraps: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        field.usesSingleLineMode = !wraps
        field.preferredMaxLayoutWidth = 460
        return field
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    /// Steps down to `.normal` first, so System Settings — which this opens, and which is
    /// where the user has to go next — comes up *over* onboarding instead of under it. The
    /// raised level is for when there is furniture to stay above, and with no permission
    /// yet there is none; `refresh` puts it back once access is granted.
    @objc private func grant() {
        window?.level = .normal
        onRequestPermission?()
    }

    @objc private func openKeyboardSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
    }

    func windowWillClose(_ notification: Notification) {
        refreshPoll.stop()
        onDismiss?()
    }
}
