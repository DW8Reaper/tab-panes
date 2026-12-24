import AppKit
import TabPanesCore

/// Settings: opening at login, which apps always float, layout metrics, the shortcut
/// recorder.
final class SettingsWindowController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    var onChange: (() -> Void)?
    var onShowAbout: (() -> Void)?
    /// True while a recorder is waiting for a keystroke. The owner suspends the
    /// global hotkeys for the duration — see `HotkeyRecorderButton`.
    var onRecordingChanged: ((Bool) -> Void)?
    /// Actions whose shortcut is not actually live, and why — a chord another app
    /// already owns, or one we deliberately left to macOS. Read after every
    /// re-registration, and shown next to the recorder so a shortcut that cannot
    /// fire never looks as though it can.
    var unavailableActions: (() -> [HotkeyAction: String])?

    private let store: ConfigStore
    private var window: NSWindow?
    private var exclusionTable: NSTableView?
    private var removeButton: NSButton?
    private var recorders: [HotkeyAction: HotkeyRecorderButton] = [:]
    private var statusLabels: [HotkeyAction: NSTextField] = [:]
    private var loginItemControl: LoginItemControl?

    private var exclusions: [String] { store.configuration.excludedBundleIDs }

    init(store: ConfigStore) {
        self.store = store
        super.init()
    }

    func show() {
        if window == nil { build() }
        window?.presentFromAgent()
        exclusionTable?.reloadData()
        refreshHotkeyRows()
        loginItemControl?.refresh()
    }

    /// Coming back from System Settings › Login Items is the usual way the login item
    /// changes behind our back, and it lands here.
    func windowDidBecomeKey(_ notification: Notification) {
        loginItemControl?.refresh()
    }

    /// Closing the window while a recorder is listening would otherwise leave the
    /// global hotkeys suspended for the rest of the session.
    func windowWillClose(_ notification: Notification) {
        guard recorders.values.contains(where: \.isRecording) else { return }
        window?.makeFirstResponder(nil)
        onRecordingChanged?(false)
    }

    // MARK: - Building

    private func build() {
        let window = NSWindow.agentWindow(
            title: "TabPanes Settings",
            size: CGSize(width: 620, height: 600),
            styleMask: [.titled, .closable, .resizable],
            delegate: self
        )
        self.window = window
        buildContent()
    }

    /// Every control, from the configuration as it stands. Separate from `build` so a
    /// reset can redraw the lot: the controls hold their own copies of the values, and
    /// writing each one back by hand is a list that silently goes stale the next time
    /// a setting is added. Rebuilding cannot.
    private func buildContent(selecting tab: Any? = nil) {
        guard let window else { return }
        recorders = [:]
        statusLabels = [:]

        let tabView = NSTabView()
        tabView.translatesAutoresizingMaskIntoConstraints = false

        let generalTab = NSTabViewItem(identifier: "general")
        generalTab.label = "General"
        generalTab.view = buildGeneralView()
        tabView.addTabViewItem(generalTab)

        let exclusionsTab = NSTabViewItem(identifier: "exclusions")
        exclusionsTab.label = "Always Float"
        exclusionsTab.view = buildExclusionsView()
        tabView.addTabViewItem(exclusionsTab)

        let layoutTab = NSTabViewItem(identifier: "layout")
        layoutTab.label = "Layout"
        layoutTab.view = buildLayoutView()
        tabView.addTabViewItem(layoutTab)

        let hotkeysTab = NSTabViewItem(identifier: "hotkeys")
        hotkeysTab.label = "Keyboard"
        hotkeysTab.view = buildHotkeysView()
        tabView.addTabViewItem(hotkeysTab)

        let content = NSView()
        content.addSubview(tabView)
        NSLayoutConstraint.activate([
            tabView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            tabView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            tabView.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            tabView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        window.contentView = content
        if let tab { tabView.selectTabViewItem(withIdentifier: tab) }
    }

    private func buildGeneralView() -> NSView {
        let container = NSView()
        let control = LoginItemControl(noteWidth: 540)
        control.translatesAutoresizingMaskIntoConstraints = false
        loginItemControl = control
        container.addSubview(control)

        let updates = NSButton(checkboxWithTitle: "Check for updates", target: self, action: #selector(toggleUpdateCheck(_:)))
        updates.state = store.configuration.checkForUpdates ? .on : .off
        updates.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(updates)
        let updatesNote = NSTextField(wrappingLabelWithString:
            "Asks GitHub for the latest release when TabPanes starts, once a day, and when you turn this on. A new one shows up in "
                + "the menu bar; nothing is downloaded or installed. This is the only time TabPanes uses the internet.")
        updatesNote.font = .systemFont(ofSize: 11)
        updatesNote.textColor = .secondaryLabelColor
        updatesNote.preferredMaxLayoutWidth = 540
        updatesNote.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(updatesNote)

        let reset = NSButton(title: "Reset All Settings…", target: self, action: #selector(confirmReset))
        reset.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(reset)
        let resetNote = NSTextField(wrappingLabelWithString:
            "Spacing, keyboard shortcuts and the Layout options go back to their defaults. "
                + "Each desktop's panes and the windows in them are kept, and so are Open at login, "
                + "Check for updates and the Always Float list, which has its own reset on its tab.")
        resetNote.font = .systemFont(ofSize: 11)
        resetNote.textColor = .secondaryLabelColor
        resetNote.preferredMaxLayoutWidth = 540
        resetNote.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(resetNote)

        // Last, and apart from the reset: it changes nothing.
        let about = NSButton(title: "About TabPanes", target: self, action: #selector(showAbout))
        about.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(about)

        NSLayoutConstraint.activate([
            control.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            control.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            control.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
            updates.topAnchor.constraint(equalTo: control.bottomAnchor, constant: 20),
            updates.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            updatesNote.topAnchor.constraint(equalTo: updates.bottomAnchor, constant: 6),
            updatesNote.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            updatesNote.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
            reset.topAnchor.constraint(equalTo: updatesNote.bottomAnchor, constant: 28),
            reset.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            resetNote.topAnchor.constraint(equalTo: reset.bottomAnchor, constant: 6),
            resetNote.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            resetNote.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
            about.topAnchor.constraint(equalTo: resetNote.bottomAnchor, constant: 28),
            about.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
        ])
        return container
    }

    @objc private func toggleUpdateCheck(_ sender: NSButton) {
        store.mutate { $0.checkForUpdates = sender.state == .on }
        onChange?()
    }

    @objc private func showAbout() { onShowAbout?() }

    // MARK: - Reset

    @objc private func confirmReset() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Reset all settings to their defaults?"
        alert.informativeText = "Spacing, keyboard shortcuts and the Layout options are reset. "
            + "Each desktop's panes and the windows in them are kept, and so are Open at login, Check for updates and the Always Float list."
        alert.alertStyle = .warning
        let resetButton = alert.addButton(withTitle: "Reset")
        resetButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.resetAllSettings()
        }
    }

    private func resetAllSettings() {
        // A recorder left listening would keep the global hotkeys suspended after the
        // view holding it is gone — the same hole `windowWillClose` plugs.
        if recorders.values.contains(where: \.isRecording) {
            window?.makeFirstResponder(nil)
            onRecordingChanged?(false)
        }
        store.mutate { $0 = $0.resettingPreferences() }
        appLog(Log.app, "app", "settings: reset all to defaults (desktop layouts kept)")
        // Re-register first, so the Keyboard rows rebuilt next read the new conflicts.
        onChange?()
        let selected = (window?.contentView?.subviews.first as? NSTabView)?.selectedTabViewItem?.identifier
        buildContent(selecting: selected)
        exclusionTable?.reloadData()
        refreshHotkeyRows()
        loginItemControl?.refresh()
    }

    private func buildExclusionsView() -> NSView {
        let container = NSView()

        let explanation = NSTextField(labelWithString:
            "Windows from these apps are never tabbed: they keep their own size and position, "
                + "float above the columns, and switching to them behaves exactly as macOS normally does.\n\n"
                + "Dialogs, sheets, popovers and other non-standard windows always float, whatever is listed here.")
        explanation.lineBreakMode = .byWordWrapping
        explanation.font = .systemFont(ofSize: 11)
        explanation.textColor = .secondaryLabelColor
        explanation.preferredMaxLayoutWidth = 560
        explanation.translatesAutoresizingMaskIntoConstraints = false

        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("bundle"))
        column.title = "Bundle Identifier"
        column.width = 420
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 22
        table.usesAlternatingRowBackgroundColors = true
        exclusionTable = table

        let scrollView = NSScrollView()
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let addRunning = NSPopUpButton()
        addRunning.addItem(withTitle: "Add Running App…")
        for app in runningAppCandidates() {
            let item = NSMenuItem(title: "\(app.localizedName ?? app.bundleIdentifier ?? "?")", action: nil, keyEquivalent: "")
            item.representedObject = app.bundleIdentifier
            item.image = app.icon
            item.image?.size = CGSize(width: 16, height: 16)
            addRunning.menu?.addItem(item)
        }
        addRunning.target = self
        addRunning.action = #selector(addRunningApp(_:))

        let addManual = NSButton(title: "Add by Bundle ID…", target: self, action: #selector(addManualBundleID))
        addManual.bezelStyle = .rounded

        let remove = NSButton(title: "Remove", target: self, action: #selector(removeSelected))
        remove.bezelStyle = .rounded
        remove.isEnabled = false
        removeButton = remove

        let buttons = NSStackView(views: [addRunning, addManual, remove])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false

        // Its own reset, apart from "Reset All Settings": see `resettingExclusions`.
        let restore = NSButton(title: "Restore Defaults…", target: self, action: #selector(confirmRestoreExclusions))
        restore.bezelStyle = .rounded
        restore.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(explanation)
        container.addSubview(scrollView)
        container.addSubview(buttons)
        container.addSubview(restore)
        NSLayoutConstraint.activate([
            explanation.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            explanation.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            explanation.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: explanation.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            scrollView.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -10),

            buttons.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            buttons.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),

            restore.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            restore.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            restore.leadingAnchor.constraint(greaterThanOrEqualTo: buttons.trailingAnchor, constant: 8),
        ])
        return container
    }

    @objc private func confirmRestoreExclusions() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Restore the default Always Float list?"
        alert.informativeText = "Apps you added are removed from the list, and any default you removed comes back. "
            + "Nothing else in Settings changes."
        alert.alertStyle = .warning
        let restoreButton = alert.addButton(withTitle: "Restore")
        restoreButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            store.mutate { $0 = $0.resettingExclusions() }
            appLog(Log.app, "app", "settings: Always Float list restored to defaults")
            exclusionTable?.deselectAll(nil)
            exclusionTable?.reloadData()
            removeButton?.isEnabled = false
            onChange?()
        }
    }

    private func buildLayoutView() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addView(metricRow(
            title: "Outer padding",
            value: store.configuration.metrics.outerPadding,
            range: 0...40,
            action: #selector(outerPaddingChanged(_:))
        ), in: .top)
        stack.addView(metricRow(
            title: "Gap between panes",
            value: store.configuration.metrics.columnGap,
            // Floored at the divider's minimum: below it the stored number changed nothing
            // on screen, so the range simply stops there.
            range: Double(LayoutEngine.minimumDividerGap)...40,
            action: #selector(columnGapChanged(_:))
        ), in: .top)
        let gapNote = NSTextField(labelWithString:
            "Wherever a pane is split — into columns or into rows — the draggable divider lives "
                + "in this gap, so it never overlaps a window. "
                + "\(Int(LayoutEngine.minimumDividerGap)) pt is the smallest it can be.")
        gapNote.font = .systemFont(ofSize: 11)
        gapNote.textColor = .secondaryLabelColor
        gapNote.lineBreakMode = .byWordWrapping
        gapNote.preferredMaxLayoutWidth = 540
        stack.addView(gapNote, in: .top)

        stack.addView(metricRow(
            title: "Space above tab bar",
            value: store.configuration.metrics.headerTopSpacing,
            range: 0...80,
            action: #selector(headerTopSpacingChanged(_:))
        ), in: .top)
        stack.addView(metricRow(
            title: "Tab bar height",
            value: store.configuration.metrics.tabBarHeight,
            range: 18...48,
            action: #selector(tabBarHeightChanged(_:))
        ), in: .top)
        stack.addView(metricRow(
            title: "Space below tab bar",
            value: store.configuration.metrics.headerBottomSpacing,
            range: 0...80,
            action: #selector(headerBottomSpacingChanged(_:))
        ), in: .top)

        // The rows above are in the order they appear on screen, top to bottom,
        // so the numbers map onto what the user is looking at.
        let stackNote = NSTextField(labelWithString:
            "Top to bottom in a column: outer padding, space above the tab bar, the tab bar, "
                + "space below it, then the windows.")
        stackNote.font = .systemFont(ofSize: 11)
        stackNote.textColor = .secondaryLabelColor
        stackNote.lineBreakMode = .byWordWrapping
        stackNote.preferredMaxLayoutWidth = 540
        stack.addView(stackNote, in: .top)

        stack.addView(metricRow(
            title: "Minimum tab width",
            value: store.configuration.metrics.minimumTabWidth,
            range: Double(LayoutMetrics.tabWidthRange.lowerBound)...Double(LayoutMetrics.tabWidthRange.upperBound),
            action: #selector(minimumTabWidthChanged(_:))
        ), in: .top)
        let tabWidthNote = NSTextField(labelWithString:
            "Tabs shrink to this width. The ones that still do not fit are in the « and » menus at the ends of the tab bar.")
        tabWidthNote.font = .systemFont(ofSize: 11)
        tabWidthNote.textColor = .secondaryLabelColor
        tabWidthNote.lineBreakMode = .byWordWrapping
        tabWidthNote.preferredMaxLayoutWidth = 540
        stack.addView(tabWidthNote, in: .top)

        let adopt = NSButton(checkboxWithTitle: "Add newly opened windows to a column automatically", target: self, action: #selector(toggleAdopt(_:)))
        adopt.state = store.configuration.adoptNewWindows ? .on : .off
        stack.addView(adopt, in: .top)

        let floatingTabs = NSButton(checkboxWithTitle: "Give floating windows a tab too, without moving or resizing them", target: self, action: #selector(toggleFloatingTabs(_:)))
        floatingTabs.state = store.configuration.tabFloatingWindows ? .on : .off
        stack.addView(floatingTabs, in: .top)

        let closeButtons = NSButton(checkboxWithTitle: "Show a close button on every tab", target: self, action: #selector(toggleTabCloseButtons(_:)))
        closeButtons.state = store.configuration.showTabCloseButtons ? .on : .off
        stack.addView(closeButtons, in: .top)

        let middleClickClose = NSButton(checkboxWithTitle: "Close a window when its tab is middle-clicked", target: self, action: #selector(toggleMiddleClickClose(_:)))
        middleClickClose.state = store.configuration.closeTabOnMiddleClick ? .on : .off
        stack.addView(middleClickClose, in: .top)

        let dryRun = NSButton(checkboxWithTitle: "Dry run — log intended moves without applying them", target: self, action: #selector(toggleDryRun(_:)))
        dryRun.state = store.configuration.dryRun ? .on : .off
        stack.addView(dryRun, in: .top)

        let note = NSTextField(labelWithString:
            "All windows in a column are given the same frame; switching tabs only changes which one is in front. "
                + "Nothing is moved on a tab switch, which is what keeps apps like IntelliJ and Firefox rendering correctly.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = 540
        stack.addView(note, in: .top)

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
        ])
        return container
    }

    // MARK: - Keyboard

    private func buildHotkeysView() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        // `allCases` order, which is the order the actions were defined in: the two
        // focus actions, then the two desktop ones, then the two move ones, then the
        // palette.
        for action in HotkeyAction.allCases {
            stack.addView(hotkeyRow(for: action), in: .top)
        }

        let note = NSTextField(labelWithString:
            "Click a shortcut to record a new one. Escape cancels, Delete clears it, and a "
                + "cleared one stays cleared after a relaunch.\n\n"
                + "A shortcut with no modifier is allowed — F13 is a perfectly good one. Be aware "
                + "that a global shortcut takes its key away from every app while it is bound, so a "
                + "bare letter or digit means you can no longer type that character anywhere. The "
                + "row says so, and Clear undoes it. Return, Enter and Space are the exception and "
                + "are refused on their own, because losing one of those would leave you unable to "
                + "work the machine at all.\n\n"
                + "Focus and move walk every tab of every column on the display with the menu bar, "
                + "left to right, crossing column boundaries. They stop at the ends rather than "
                + "wrapping — as does desktop switching.\n\n"
                + "The action palette is where a named destination lives: every desktop, every pane "
                + "of the desktop in front, and the layout, Settings, Inspector and Quit actions "
                + "from the status menu. It replaces the old “move window to previous/next desktop” "
                + "shortcuts, which could only step one desktop at a time.\n\n"
                + "Moving a window to a desktop carries it there and follows it, and it joins the "
                + "same column number on arrival. It needs that desktop's own “Switch to Desktop N” "
                + "shortcut enabled in System Settings → Keyboard Shortcuts → Mission Control — a "
                + "desktop without one is shown in the palette with that as the reason — and if it "
                + "cannot take hold of the window, the palette says so rather than guessing.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.lineBreakMode = .byWordWrapping
        note.preferredMaxLayoutWidth = 540
        stack.addView(note, in: .top)

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
        ])
        return container
    }

    private func hotkeyRow(for action: HotkeyAction) -> NSView {
        let label = NSTextField(labelWithString: action.description)
        label.alignment = .right

        let recorder = HotkeyRecorderButton()
        recorder.setShortcut(binding(for: action).shortcutLabel)
        recorder.onRecordingChanged = { [weak self] isRecording in
            self?.onRecordingChanged?(isRecording)
        }
        recorder.onRecord = { [weak self] keyCode, modifiers, keyLabel in
            self?.record(keyCode: keyCode, modifiers: modifiers, keyLabel: keyLabel, for: action) ?? false
        }
        recorder.onClear = { [weak self] in self?.clearHotkey(for: action) }
        recorders[action] = recorder

        let clear = NSButton(title: "Clear", target: self, action: #selector(clearHotkey(_:)))
        clear.bezelStyle = .rounded
        clear.tag = HotkeyAction.allCases.firstIndex(of: action) ?? 0

        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        statusLabels[action] = status

        let row = NSStackView(views: [label, recorder, clear, status])
        row.orientation = .horizontal
        row.spacing = 8
        label.widthAnchor.constraint(equalToConstant: 170).isActive = true
        // Wide enough for the "Type a shortcut…" prompt, so the button does not
        // resize the moment it starts recording.
        recorder.widthAnchor.constraint(equalToConstant: 140).isActive = true
        return row
    }

    private func binding(for action: HotkeyAction) -> HotkeyBinding {
        store.configuration.hotkeys.first { $0.action == action } ?? .default(for: action)
    }

    /// Keys that may never be bound **without a modifier**, whatever else is allowed.
    ///
    /// Escape is here for completeness rather than effect — the recorder swallows it
    /// as "cancel" and it never reaches this method — but leaving it out would make
    /// the set look like a considered list of two.
    private static let neverBareKeyCodes: Set<UInt32> = [
        36, // ↩ Return
        76, // ⌤ keypad Enter
        49, // Space
        53, // ⎋ Escape
    ]

    /// Store a recorded chord, or refuse it and say why. Returning false leaves
    /// the recorder listening, so the user can simply press something else.
    private func record(keyCode: UInt32, modifiers: CarbonModifiers, keyLabel: String, for action: HotkeyAction) -> Bool {
        // **A modifier-less chord is allowed, on purpose.** It used to be refused,
        // because a Carbon global hotkey *consumes* the keystroke: bind a bare `T`
        // and the letter stops reaching every app on the machine until it is
        // unbound. That is a real cost, but it is the user's to weigh — F13 and the
        // navigation keys are exactly what a bare binding is for, and the refusal
        // blocked those too. So the cost is stated instead of enforced, standing on
        // the row for as long as the binding does (`refreshHotkeyRows`), and the way
        // back is always **Clear** — reachable with the mouse alone, from a status
        // menu that no keyboard binding can take away.
        //
        // Two keys cannot be recorded at all, and that is the recorder's own doing:
        // `HotkeyRecorderButton.handle` spends bare Escape on cancelling and
        // Delete/Backspace on clearing.
        //
        // And three are refused *bare* whatever the user's appetite for risk. Return,
        // Enter and Space are how you confirm, and how you type a gap, in every app on
        // the machine — taking one of those globally does not cost the user a
        // character, it costs them the ability to use the computer, including the
        // Settings window they would have to reach to undo it. With any modifier at
        // all they are ordinary chords and allowed.
        if modifiers.isEmpty, Self.neverBareKeyCodes.contains(keyCode) {
            statusLabels[action]?.stringValue = "\(keyLabel) needs a modifier"
            statusLabels[action]?.textColor = .systemRed
            return false
        }
        // Two of our actions on one chord is a conflict `RegisterEventHotKey`
        // would reject anyway — better to name the other action than to create it.
        if let clash = store.configuration.hotkeys.first(where: {
            $0.action != action && $0.keyCode == keyCode && $0.modifiers == modifiers
        }) {
            statusLabels[action]?.stringValue = "already used by “\(clash.action)”"
            statusLabels[action]?.textColor = .systemRed
            return false
        }
        setBinding(HotkeyBinding(action: action, keyCode: keyCode, modifiers: modifiers, keyLabel: keyLabel))
        return true
    }

    @objc private func clearHotkey(_ sender: NSButton) {
        let actions = HotkeyAction.allCases
        guard actions.indices.contains(sender.tag) else { return }
        clearHotkey(for: actions[sender.tag])
    }

    /// A cleared shortcut is `keyCode == nil` and stays in the file. Removing the
    /// entry instead would make `migrate` treat it as never configured and hand the
    /// default back on the next launch.
    private func clearHotkey(for action: HotkeyAction) {
        setBinding(HotkeyBinding(action: action, keyCode: nil, modifiers: []))
    }

    private func setBinding(_ binding: HotkeyBinding) {
        store.mutate { configuration in
            if let index = configuration.hotkeys.firstIndex(where: { $0.action == binding.action }) {
                configuration.hotkeys[index] = binding
            } else {
                configuration.hotkeys.append(binding)
            }
        }
        // Re-registers through `AppDelegate.applyConfiguration`, so the new chord
        // works immediately — and so `conflictingActions` below is up to date.
        onChange?()
        refreshHotkeyRows()
    }

    private func refreshHotkeyRows() {
        let unavailable = unavailableActions?() ?? [:]
        for action in HotkeyAction.allCases {
            let binding = binding(for: action)
            recorders[action]?.setShortcut(binding.shortcutLabel)
            let status = statusLabels[action]
            if let reason = unavailable[action] {
                status?.stringValue = reason
                status?.textColor = .systemOrange
            } else if !binding.isCleared, binding.modifiers.isEmpty {
                // Not a refusal — see `record`. It stays on the row because the
                // consequence is permanent while the binding is, and because the
                // keystroke that proves it is one the user cannot type anywhere.
                status?.stringValue = "no modifier — this key is taken from every app"
                status?.textColor = .systemOrange
            } else {
                status?.stringValue = ""
                status?.textColor = .secondaryLabelColor
            }
        }
    }

    private func metricRow(title: String, value: CGFloat, range: ClosedRange<Double>, action: Selector) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        label.preferredMaxLayoutWidth = 180

        // A stored value outside the row's range — a gap saved below the floor before the
        // floor was the range — shows as what is actually used, not as a number the
        // stepper would immediately contradict.
        let value = min(max(value, CGFloat(range.lowerBound)), CGFloat(range.upperBound))
        let field = NSTextField(string: "\(Int(value))")
        field.alignment = .right
        field.target = self
        field.action = action

        let stepper = NSStepper()
        stepper.minValue = range.lowerBound
        stepper.maxValue = range.upperBound
        stepper.increment = 1
        stepper.doubleValue = Double(value)
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = action

        let row = NSStackView(views: [label, field, stepper])
        row.orientation = .horizontal
        row.spacing = 8
        label.widthAnchor.constraint(equalToConstant: 180).isActive = true
        field.widthAnchor.constraint(equalToConstant: 60).isActive = true
        // Both controls drive the same action, so the handler has to tell the two
        // apart when it syncs them — and it has to tell them apart from the label,
        // which is an `NSTextField` as well.
        field.tag = Self.valueFieldTag
        stepper.tag = Self.stepperTag
        return row
    }

    private static let valueFieldTag = 1
    private static let stepperTag = 2

    private func runningAppCandidates() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
            .filter { !exclusions.contains($0.bundleIdentifier!) }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { exclusions.count }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard row < exclusions.count else { return nil }
        return exclusions[row]
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton?.isEnabled = exclusionTable?.selectedRow ?? -1 >= 0
    }

    // MARK: - Actions

    @objc private func addRunningApp(_ sender: NSPopUpButton) {
        guard let bundleID = sender.selectedItem?.representedObject as? String else { return }
        store.mutate {
            guard !$0.excludedBundleIDs.contains(bundleID) else { return }
            $0.excludedBundleIDs.append(bundleID)
        }
        sender.selectItem(at: 0)
        exclusionTable?.reloadData()
        onChange?()
    }

    @objc private func addManualBundleID() {
        let alert = NSAlert()
        alert.messageText = "Add app to the always-float list"
        alert.informativeText = "Enter the bundle identifier, for example com.jetbrains.intellij."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "com.example.app"
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let bundleID = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else { return }
        store.mutate {
            guard !$0.excludedBundleIDs.contains(bundleID) else { return }
            $0.excludedBundleIDs.append(bundleID)
        }
        exclusionTable?.reloadData()
        onChange?()
    }

    @objc private func removeSelected() {
        guard let row = exclusionTable?.selectedRow, row >= 0, row < exclusions.count else { return }
        let bundleID = exclusions[row]
        store.mutate { $0.excludedBundleIDs.removeAll { $0 == bundleID } }
        exclusionTable?.reloadData()
        onChange?()
    }

    @objc private func tabBarHeightChanged(_ sender: NSControl) {
        updateMetric(from: sender) { $0.tabBarHeight = $1 }
    }

    @objc private func columnGapChanged(_ sender: NSControl) {
        updateMetric(from: sender) { $0.columnGap = $1 }
    }

    @objc private func outerPaddingChanged(_ sender: NSControl) {
        updateMetric(from: sender) { $0.outerPadding = $1 }
    }

    @objc private func headerTopSpacingChanged(_ sender: NSControl) {
        updateMetric(from: sender) { $0.headerTopSpacing = $1 }
    }

    @objc private func headerBottomSpacingChanged(_ sender: NSControl) {
        updateMetric(from: sender) { $0.headerBottomSpacing = $1 }
    }

    @objc private func minimumTabWidthChanged(_ sender: NSControl) {
        updateMetric(from: sender) { $0.minimumTabWidth = $1 }
    }

    private func updateMetric(from sender: NSControl, _ apply: (inout LayoutMetrics, CGFloat) -> Void) {
        let controls = (sender.superview as? NSStackView)?.views.compactMap { $0 as? NSControl } ?? []
        let stepper = controls.first { $0.tag == Self.stepperTag } as? NSStepper

        // Clamp to the row's own range. The stepper enforces it for its own
        // buttons, but a number typed into the field arrives unclamped and would
        // otherwise be stored while the stepper snapped to a different one.
        var value = sender.doubleValue
        if let stepper { value = min(max(value, stepper.minValue), stepper.maxValue) }
        value = max(0, value.rounded())

        store.mutate { apply(&$0.metrics, CGFloat(value)) }

        // Matched by tag, not by class: the row's *label* is an `NSTextField`
        // too, and a bare `is NSTextField` test overwrote its title with the
        // number. The sender is written back as well, so a typed value that was
        // clamped or reformatted shows what was actually stored.
        for control in controls {
            switch control.tag {
            case Self.valueFieldTag: control.stringValue = "\(Int(value))"
            case Self.stepperTag: control.doubleValue = value
            default: break
            }
        }
        onChange?()
    }

    @objc private func toggleAdopt(_ sender: NSButton) {
        store.mutate { $0.adoptNewWindows = sender.state == .on }
        onChange?()
    }

    @objc private func toggleFloatingTabs(_ sender: NSButton) {
        store.mutate { $0.tabFloatingWindows = sender.state == .on }
        onChange?()
    }

    @objc private func toggleTabCloseButtons(_ sender: NSButton) {
        store.mutate { $0.showTabCloseButtons = sender.state == .on }
        onChange?()
    }

    @objc private func toggleMiddleClickClose(_ sender: NSButton) {
        store.mutate { $0.closeTabOnMiddleClick = sender.state == .on }
        onChange?()
    }

    @objc private func toggleDryRun(_ sender: NSButton) {
        store.mutate { $0.dryRun = sender.state == .on }
        onChange?()
    }
}
