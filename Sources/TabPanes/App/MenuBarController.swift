import AppKit
import TabPanesCore
import TabPanesPlatform

/// The status-item menu. Rebuilt each time it opens so it always reflects the
/// space that is actually in front.
final class MenuBarController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    var onOpenSettings: (() -> Void)?
    var onOpenDiagnostics: (() -> Void)?
    var onOpenInspector: (() -> Void)?
    var onOpenOnboarding: (() -> Void)?
    var onOpenAbout: (() -> Void)?
    var onConfigurationChanged: (() -> Void)?
    var availableUpdate: (() -> ReleaseVersion?)?

    private let store: ConfigStore
    private let controller: TabController
    private let spaces: SpaceRegistry
    private let displays: DisplayRegistry
    private let switcher: SpaceSwitcher

    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    init(
        store: ConfigStore,
        controller: TabController,
        spaces: SpaceRegistry,
        displays: DisplayRegistry,
        switcher: SpaceSwitcher
    ) {
        self.store = store
        self.controller = controller
        self.spaces = spaces
        self.displays = displays
        self.switcher = switcher
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        menu.delegate = self
        statusItem.menu = menu
        refreshStatus()
    }

    // MARK: - Which display the menu acts on, and which one the tooltip describes
    //
    // Two different questions, and they are allowed to disagree — both answers name
    // the display they mean, so neither can mislead. The *icon* asks neither question
    // any more; see `StatusItemIcon`.

    /// The display the **menu** acts on: the one whose menu bar was clicked.
    ///
    /// Everything in the menu — the summary and every action — is scoped to this one
    /// display, so what you see and what you change are the same thing. Asking the
    /// system "which display is active" is not good enough here: that answer falls
    /// back to wherever the pointer happens to be, which is why the menu used to
    /// describe some other display's desktop.
    private var targetDisplay: DisplayInfo? {
        if let screen = statusItem.button?.window?.screen,
           let displayID = screen.displayID,
           let uuid = DisplayRegistry.uuidString(for: displayID),
           let display = displays.display(uuid: uuid) {
            return display
        }
        return iconDisplay
    }

    private var targetKey: SpaceKey? {
        targetDisplay.map { spaces.currentKey(onDisplay: $0) }
    }

    private var targetSettings: SpaceSettings? {
        targetKey.map { store.configuration.settings(for: $0) }
    }

    /// The display the **tooltip** describes: the one that owns the menu bar.
    ///
    /// The *icon* describes no display at all any more — see `StatusItemIcon` for why
    /// it cannot. The tooltip still can, because it **names the display it means**, so
    /// reading it on the wrong menu bar is confusing at worst and never wrong.
    private var iconDisplay: DisplayInfo? { controller.activeDisplay }

    private var iconKey: SpaceKey? {
        iconDisplay.map { spaces.currentKey(onDisplay: $0) }
    }

    // MARK: - Status item

    func refreshStatus() {
        guard let button = statusItem.button else { return }
        // Paused outranks the app's own mark: while it is showing, the layout on
        // screen is not one this app is maintaining. Safe to switch on, unlike the
        // per-desktop mode, because a suspension is app-wide.
        if let summary = controller.suspensionSummary {
            button.image = StatusItemIcon.paused
            button.image?.isTemplate = true
            button.toolTip = summary
            return
        }
        // One mark on every menu bar, whatever each desktop is doing. A single
        // `NSStatusItem` is mirrored to all of them, so anything desktop-specific here
        // is wrong on some display by construction — see `StatusItemIcon`.
        let update = availableUpdate?()
        button.image = update == nil ? StatusItemIcon.tabbed : StatusItemIcon.updateAvailable
        // The tooltip is where the current desktop *is* described, and it names the
        // display it means, so it cannot mislead the way the icon did.
        button.toolTip = summary(display: iconDisplay, key: iconKey)
            + (update.map { "\nTabPanes \($0) is available" } ?? "")
    }

    /// Always names its display, which is what lets the tooltip and the menu header
    /// describe different ones without either being wrong.
    ///
    /// - Parameters:
    ///   - display: whichever notion of "current" the caller means — the menu bar's
    ///     owner for the tooltip, the clicked menu bar for the menu's header, and the
    ///     menu bar's owner again for the action palette's header, which is the third
    ///     caller and the reason this is not private.
    func summary(display: DisplayInfo?, key: SpaceKey?) -> String {
        guard let display, let key else { return "No display" }
        let settings = store.configuration.settings(for: key)
        let index = spaces.currentUserSpaceIndex(onDisplay: display)
        let space = index.map { "Desktop \($0)" } ?? "Current desktop"
        let shape: String
        if settings.mode == .tabbed {
            let columns = controller.topLevelColumnCount(for: key)
            let panes = controller.panes(for: key).count
            // Panes are only worth saying when there are more of them than columns,
            // which is exactly when the user has split one into rows.
            shape = panes > columns
                ? "tabbed, \(columns) column\(columns == 1 ? "" : "s"), \(panes) panes"
                : "tabbed, \(columns) column\(columns == 1 ? "" : "s")"
        } else {
            shape = "native"
        }
        return "\(space) on \(display.name) — \(shape)"
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Refreshes the tooltip; the icon itself no longer depends on anything.
        refreshStatus()
        menu.removeAllItems()

        if !AXBridge.isTrusted {
            let warning = NSMenuItem(title: "Accessibility permission required", action: #selector(openOnboarding), keyEquivalent: "")
            warning.target = self
            warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            menu.addItem(warning)
            menu.addItem(.separator())
        }

        // Before the ordinary sections: while paused, nothing below describes what
        // is actually on screen, and the way out has to be the first thing offered.
        if let summary = controller.suspensionSummary {
            let paused = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
            paused.isEnabled = false
            paused.image = NSImage(systemSymbolName: "pause.circle", accessibilityDescription: nil)
            menu.addItem(paused)

            let restore = NSMenuItem(title: "Restore layout now", action: #selector(restoreNow), keyEquivalent: "")
            restore.target = self
            menu.addItem(restore)
            menu.addItem(.separator())
        }

        if let update = availableUpdate?() {
            let item = NSMenuItem(title: "Update available: \(update)…", action: #selector(openLatestRelease), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
            menu.addItem(item)
            menu.addItem(.separator())
        }

        // The *menu's* display, which may not be the one the tooltip describes — the
        // header naming it is what makes that unambiguous.
        let header = NSMenuItem(title: summary(display: targetDisplay, key: targetKey), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if store.configuration.dryRun {
            let dryRun = NSMenuItem(title: "Dry run — nothing is being moved", action: nil, keyEquivalent: "")
            dryRun.isEnabled = false
            menu.addItem(dryRun)
        }
        if !PrivateSymbols.allResolved {
            let degraded = NSMenuItem(title: "Some system APIs unavailable — see Diagnostics", action: #selector(openDiagnostics), keyEquivalent: "")
            degraded.target = self
            menu.addItem(degraded)
        }

        menu.addItem(.separator())
        addLayoutSection(to: menu)
        addSwitchHealth(to: menu)
        menu.addItem(.separator())

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let inspector = NSMenuItem(title: "Window Inspector…", action: #selector(openInspector), keyEquivalent: "")
        inspector.target = self
        menu.addItem(inspector)

        let diagnostics = NSMenuItem(title: "Diagnostics…", action: #selector(openDiagnostics), keyEquivalent: "")
        diagnostics.target = self
        menu.addItem(diagnostics)

        let dryRunToggle = NSMenuItem(title: "Dry Run (log, don't move)", action: #selector(toggleDryRun), keyEquivalent: "")
        dryRunToggle.target = self
        dryRunToggle.state = store.configuration.dryRun ? .on : .off
        menu.addItem(dryRunToggle)

        menu.addItem(.separator())
        addAboutAndQuit(to: menu)
    }

    private func addAboutAndQuit(to menu: NSMenu) {
        let about = NSMenuItem(title: "About TabPanes", action: #selector(openAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let quit = NSMenuItem(title: "Quit TabPanes", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func addLayoutSection(to menu: NSMenu) {
        guard let key = targetKey else { return }
        let settings = store.configuration.settings(for: key)

        let native = NSMenuItem(title: "Native layout", action: #selector(setNative), keyEquivalent: "")
        native.target = self
        native.state = settings.mode == .native ? .on : .off
        menu.addItem(native)

        let tabbed = NSMenuItem(title: "Tabbed layout", action: #selector(setTabbed), keyEquivalent: "")
        tabbed.target = self
        tabbed.state = settings.mode == .tabbed ? .on : .off
        menu.addItem(tabbed)

        // **No "Columns" submenu.** It was the only way to shape a space before the
        // header buttons existed, and it is now both redundant and destructive: "make
        // N columns" rebuilds the root as a flat row, so choosing it would silently
        // throw away every split the user had nested. Add-column and
        // split-horizontally do the same job in place, one pane at a time, and never
        // discard anything. A fresh tabbed space still starts as two columns
        // (`SpaceSettings.default`), which is where the buttons take over.

        if settings.mode == .tabbed {
            // Both are dimmed when they would do nothing, which is also how the
            // menu says whether any window here is at a hand-chosen size. The
            // enabled state comes from `validateMenuItem`, not from setting
            // `isEnabled` — `NSMenu` auto-enables anything whose target responds
            // and would throw that away as the menu opens.
            let refit = NSMenuItem(title: "Refit all windows", action: #selector(refitAll), keyEquivalent: "")
            refit.target = self
            menu.addItem(refit)

            let resetSizes = NSMenuItem(title: "Reset pane sizes", action: #selector(resetPaneSizes), keyEquivalent: "")
            resetSizes.target = self
            menu.addItem(resetSizes)
        }

        // Per-pane tab lists, so a window can be reached without hunting for
        // its tab — useful while the tab bar is still being trusted. Numbered by
        // place in reading order, which is the order the keyboard walks them in.
        if settings.mode == .tabbed, let stacks = controller.stacks(for: key), !stacks.allWindows.isEmpty {
            for (number, pane) in stacks.numberedPanes {
                let windows = stacks.windows(inPane: pane)
                guard !windows.isEmpty else { continue }
                let paneItem = NSMenuItem(title: PaneNaming.title(number), action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                for windowID in windows {
                    let item = NSMenuItem(title: tabTitle(windowID), action: #selector(activateTab(_:)), keyEquivalent: "")
                    item.target = self
                    item.tag = Int(windowID)
                    item.state = stacks.activeWindow(inPane: pane) == windowID ? .on : .off
                    submenu.addItem(item)
                }
                paneItem.submenu = submenu
                menu.addItem(paneItem)
            }
        }
    }

    /// There is no desktop list here any more (removed 2026-12-05): desktops are
    /// switched with `⌃←/→` or from the palette. What stays is the warning that the
    /// last switch we posted did not land, since that is a setup problem worth
    /// surfacing where the user looks first.
    private func addSwitchHealth(to menu: NSMenu) {
        if switcher.primaryHealth == .unhealthy {
            // Not "fell back to something slower" any more: it means the switch we
            // asked for did not actually land, which is almost always a Mission
            // Control shortcut that is not enabled.
            let item = NSMenuItem(title: "Last desktop switch did not land — see Diagnostics", action: #selector(openDiagnostics), keyEquivalent: "")
            item.target = self
            menu.addItem(.separator())
            menu.addItem(item)
        }
    }

    private func tabTitle(_ windowID: WindowID) -> String {
        guard let snapshot = controller.snapshot(of: windowID) else { return "Window \(windowID)" }
        return snapshot.qualifiedTitle
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(refitAll):
            return targetKey.map { controller.hasManuallySizedWindows(for: $0) } ?? false
        case #selector(resetPaneSizes):
            return targetKey.map { controller.hasResizedPanes(for: $0) } ?? false
        default:
            return true
        }
    }

    // MARK: - Actions

    @objc private func setNative() {
        guard let key = targetKey else { return }
        controller.setMode(.native, for: key)
        refreshStatus()
    }

    @objc private func setTabbed() {
        guard let key = targetKey else { return }
        controller.setMode(.tabbed, for: key)
        refreshStatus()
    }

    @objc private func refitAll() {
        guard let key = targetKey else { return }
        controller.refitAllPanes(for: key)
    }

    @objc private func resetPaneSizes() {
        guard let key = targetKey else { return }
        controller.resetPaneSizes(for: key)
    }

    @objc private func activateTab(_ sender: NSMenuItem) {
        controller.activateTab(WindowID(sender.tag), source: "menu")
    }

    @objc private func restoreNow() {
        controller.restoreNow()
    }

    @objc private func toggleDryRun() {
        store.mutate { $0.dryRun.toggle() }
        onConfigurationChanged?()
    }

    @objc private func openSettings() { onOpenSettings?() }
    @objc private func openDiagnostics() { onOpenDiagnostics?() }
    @objc private func openInspector() { onOpenInspector?() }
    @objc private func openOnboarding() { onOpenOnboarding?() }
    @objc private func openLatestRelease() { NSWorkspace.shared.open(AppLinks.latestRelease) }
    @objc private func openAbout() { onOpenAbout?() }
}
