import AppKit

/// "Open at login": a checkbox, a line saying what it means right now, and — only while
/// macOS is waiting for the user's approval — the button to where they give it.
///
/// One view shared by Settings and onboarding, so the two can never describe the setting
/// differently. It holds no state of its own: `refresh` re-reads `LoginItem.state` every
/// time, because the user can change this in System Settings behind our back.
final class LoginItemControl: NSStackView {
    private let checkbox = NSButton(checkboxWithTitle: "Open TabPanes at login", target: nil, action: nil)
    private let note = NSTextField(wrappingLabelWithString: "")
    private let approveButton = NSButton(title: "Open Login Items…", target: nil, action: nil)
    /// The last register/unregister error. Kept across refreshes — onboarding refreshes
    /// every second and would otherwise wipe it before it could be read — and cleared by
    /// the next attempt.
    private var failure: String?

    init(noteWidth: CGFloat) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6

        checkbox.target = self
        checkbox.action = #selector(toggle(_:))
        note.font = .systemFont(ofSize: 11)
        note.preferredMaxLayoutWidth = noteWidth
        approveButton.bezelStyle = .rounded
        approveButton.target = self
        approveButton.action = #selector(openLoginItems)

        addView(checkbox, in: .top)
        addView(note, in: .top)
        addView(approveButton, in: .top)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func refresh() {
        let state = LoginItem.state
        approveButton.isHidden = state != .needsApproval
        switch state {
        case .on:
            checkbox.isEnabled = true
            checkbox.state = .on
            setNote("Opens automatically when you log in. Also listed in System Settings › General › Login Items.", warning: false)
        case .off:
            checkbox.isEnabled = true
            checkbox.state = .off
            setNote("Start it yourself after logging in.", warning: false)
        case .needsApproval:
            checkbox.isEnabled = true
            checkbox.state = .on
            setNote("macOS is waiting for you to allow it in System Settings › General › Login Items — "
                + "until then it will not open at login.", warning: true)
        case .unavailable(let reason):
            // Disabled rather than hidden: the reason is the useful part, and it needs a
            // control to be the reason *for*.
            checkbox.isEnabled = false
            checkbox.state = .off
            setNote(reason, warning: false)
        }
        if let failure { setNote(failure, warning: true) }
    }

    private func setNote(_ text: String, warning: Bool) {
        note.stringValue = text
        note.textColor = warning ? .systemOrange : .secondaryLabelColor
    }

    @objc private func toggle(_ sender: NSButton) {
        failure = nil
        do {
            try LoginItem.setEnabled(sender.state == .on)
        } catch {
            failure = "Could not change this: \(error.localizedDescription)"
        }
        // Whatever was asked, the box shows what macOS now says.
        refresh()
    }

    @objc private func openLoginItems() {
        LoginItem.openLoginItemsSettings()
    }
}
