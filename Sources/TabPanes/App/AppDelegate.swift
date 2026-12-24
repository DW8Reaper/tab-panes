import AppKit
import TabPanesCore
import TabPanesPlatform

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ConfigStore()
    private let displays = DisplayRegistry()
    private lazy var spaces = SpaceRegistry(displays: displays)
    private let windows = WindowRegistry()
    private lazy var placement = Placement(registry: windows, isDryRun: { [store] in store.configuration.dryRun })
    private let dragMonitor = DragMonitor()
    private lazy var switcher = SpaceSwitcher(displays: displays, spaces: spaces)
    private lazy var spaceMover = WindowSpaceMover(windows: windows, placement: placement)
    private let hotkeys = HotkeyManager()
    private let sleepWake = SleepWakeMonitor()
    private let aboutBox = AboutBox()
    private let updates = UpdateChecker()
    private lazy var controller = TabController(
        store: store,
        displays: displays,
        spaces: spaces,
        windows: windows,
        placement: placement,
        dragMonitor: dragMonitor,
        spaceMover: spaceMover,
        sleepWake: sleepWake
    )

    private var menuBar: MenuBarController!
    private var onboarding: OnboardingWindowController?
    private var settingsWindow: SettingsWindowController?
    private var diagnosticsWindow: TextWindowController?
    private var inspectorWindow: TextWindowController?
    private var restorePrompt: RestorePromptPanel?
    private var actionPalette: ActionPalettePanel?
    /// The window the palette on screen is acting on, so right-clicking the *same* tab
    /// again closes it the way a menu does, while a different tab re-opens it there.
    /// Nil for the chord, which has no tab of its own to compare against.
    private var paletteSubjectID: WindowID?

    /// Poll for the permission being granted while onboarding is on screen —
    /// macOS gives no notification for it.
    private let trustPoll = RepeatingTask()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        if CommandLine.arguments.contains("--dry-run") {
            store.mutate { $0.dryRun = true }
            appLog(Log.app, "app", "--dry-run: no window will actually be moved")
        }

        menuBar = MenuBarController(store: store, controller: controller, spaces: spaces, displays: displays, switcher: switcher)
        menuBar.onOpenSettings = { [weak self] in self?.showSettings() }
        menuBar.onOpenDiagnostics = { [weak self] in self?.showDiagnostics() }
        menuBar.onOpenInspector = { [weak self] in self?.showInspector() }
        menuBar.onOpenOnboarding = { [weak self] in self?.showOnboarding() }
        menuBar.onOpenAbout = { [weak self] in self?.aboutBox.show() }
        menuBar.availableUpdate = { [updates] in updates.available }
        menuBar.onConfigurationChanged = { [weak self] in self?.applyConfiguration() }

        updates.onChange = { [weak self] in self?.menuBar.refreshStatus() }
        updates.setEnabled(store.configuration.checkForUpdates)

        controller.onModelChanged = { [weak self] in self?.menuBar.refreshStatus() }
        controller.onSuspensionChanged = { [weak self] in self?.suspensionChanged() }
        // A refused move used to be a beep and a log line. The sentence is already
        // written — put it where the user is looking.
        controller.onMoveFailed = { [weak self] reason in self?.palette().showFailure(reason) }
        // A tab is a window the user is already pointing at, so right-clicking one opens
        // the same palette for *that* window rather than the focused one.
        controller.onTabContextMenu = { [weak self] windowID, displayUUID in
            self?.showActionPalette(forTab: windowID, onDisplayUUID: displayUUID)
        }
        // Don't wait for the system's space-change notification to redraw: after a
        // fast switch the new space's tab bars should already be correct.
        switcher.onSwitchCompleted = { [weak self] in self?.controller.spaceDidChange() }
        controller.switchDesktop = { [weak self] index, display in
            await self?.switcher.switchAndWait(toUserSpace: index, on: display) ?? false
        }

        // Forget spaces that were never configured, so the file does not grow a
        // dead entry for every desktop the user ever visited.
        store.mutate { $0.pruneUnconfigured() }

        hotkeys.onAction = { [weak self] action in self?.perform(action) }

        appLog(Log.app, "app", "launched — private symbols \(PrivateSymbols.allResolved ? "all resolved" : "PARTIALLY resolved, see diagnostics")")

        hotkeys.register(bindingsToRegister)
        if AXBridge.isTrusted {
            startManaging()
        } else {
            // Nothing can be inspected or moved without Accessibility, so the
            // only useful thing to do is ask for it. Onboarding polls for the grant.
            showOnboarding()
        }
    }

    private func screen(for display: DisplayInfo) -> NSScreen? {
        NSScreen.screens.first { $0.displayID.flatMap(DisplayRegistry.uuidString(for:)) == display.uuid }
    }

    /// Prints the diagnostics report without starting the UI, so private-symbol
    /// resolution can be checked from a script after an OS update.
    func runHeadlessDiagnostics() {
        _ = SkyLightBridge.shared // force symbol resolution
        print(report.diagnosticsText())
    }

    /// One-shot read-only model dump. Lets the window registry and classifier be
    /// exercised from a terminal that already has Accessibility permission,
    /// without granting it to a GUI bundle first. Nothing is mutated.
    func runHeadlessInspection() {
        guard AXBridge.isTrusted else {
            FileHandle.standardError.write(Data("""
                error: Accessibility permission not granted to this process.

                Grant it to the terminal running this command in
                \(AccessibilityPane.current()).

                """.utf8))
            exit(1)
        }
        windows.refresh()
        print(report.inspectorText())
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
        hotkeys.unregisterAll()
    }

    // MARK: - Startup

    private func startManaging() {
        guard AXBridge.isTrusted else { return }
        controller.start()
        dragMonitor.start()
        sleepWake.start()
        menuBar.refreshStatus()
        appLog(Log.app, "app", "managing windows (\(displays.displays.count) display(s), \(spaces.isDegraded ? "space enumeration degraded" : "space enumeration available"))")
    }

    private func startTrustPolling() {
        trustPoll.start(every: 1.0) { [weak self] in
            guard let self, AXBridge.isTrusted else { return true }
            onboarding?.permissionGranted()
            startManaging()
            return false
        }
    }

    /// The app paused or resumed. The status item follows either way; the floating
    /// prompt appears only once the controller has decided the wait is unreasonable.
    private func suspensionChanged() {
        menuBar.refreshStatus()
        guard controller.isSuspended, controller.shouldShowRestorePrompt else {
            restorePrompt?.hidePanel()
            return
        }
        if restorePrompt == nil {
            restorePrompt = RestorePromptPanel()
            restorePrompt?.onRestore = { [weak self] in self?.controller.restoreNow() }
        }
        restorePrompt?.show(message: controller.suspensionSummary ?? "Paused")
    }

    private func applyConfiguration() {
        hotkeys.register(bindingsToRegister)
        controller.configurationChanged()
        updates.setEnabled(store.configuration.checkForUpdates)
    }

    // MARK: - Hotkey actions

    /// The bindings to actually register, and the ones deliberately left alone.
    ///
    /// Our default desktop shortcut is `⌃←/→`, which is *also* macOS's factory
    /// chord for "Move left/right a space". Where the user still has that enabled,
    /// registering ours is a fight with no clean win: whichever side the window
    /// server dispatches to, the action's own job is to **post that same chord**, so
    /// if it reached us we would post the chord we own and re-trigger ourselves.
    ///
    /// Standing down is simpler and behaves better. The keystroke still switches
    /// desktops — macOS does it — and the tab model follows through the
    /// `activeSpaceDidChange` notification exactly as it does for a switch made with
    /// Mission Control. What is lost is the beep at the ends of the desktop list,
    /// which is worth saying out loud in Settings and diagnostics rather than
    /// leaving the row looking live.
    private var actionsLeftToMacOS: Set<HotkeyAction> {
        var left: Set<HotkeyAction> = []
        for binding in store.configuration.hotkeys {
            let forward: Bool
            switch binding.action {
            case .spaceLeft: forward = false
            case .spaceRight: forward = true
            default: continue
            }
            if SpaceSwitcher.relativeShortcut(forward: forward)?.matches(binding) == true {
                left.insert(binding.action)
            }
        }
        return left
    }

    private var bindingsToRegister: [HotkeyBinding] {
        let left = actionsLeftToMacOS
        for action in left {
            appLog(Log.app, "app", "leaving \(action) to macOS — its chord is the OS's own “Move a space” shortcut")
        }
        return store.configuration.hotkeys.filter { !left.contains($0.action) }
    }

    /// The six directional actions plus the palette. The window ones beep when they
    /// run out of tabs; the desktop ones beep inside `SpaceSwitcher`, which is where
    /// the end of the desktop list is known. The palette beeps at nothing — it is a
    /// list of destinations, and an unreachable one is a disabled row with a reason.
    private func perform(_ action: HotkeyAction) {
        // Every firing is logged. Without this there was no way to tell "the chord
        // never reached us" from "the action ran and did nothing", which is most of
        // the work in diagnosing a shortcut.
        appLog(Log.app, "app", "hotkey → \(action)")
        switch action {
        case .focusTabLeft:
            if !controller.focusAdjacentTab(forward: false) { EdgeFeedback.beep() }
        case .focusTabRight:
            if !controller.focusAdjacentTab(forward: true) { EdgeFeedback.beep() }
        case .spaceLeft:
            switcher.switchRelative(-1)
        case .spaceRight:
            switcher.switchRelative(1)
        case .moveWindowLeft:
            if !controller.moveFocusedWindow(forward: false) { EdgeFeedback.beep() }
        case .moveWindowRight:
            if !controller.moveFocusedWindow(forward: true) { EdgeFeedback.beep() }
        case .showActionPalette:
            toggleActionPalette()
        }
    }

    // MARK: - The action palette

    private var paletteBuilder: PaletteBuilder {
        PaletteBuilder(
            controller: controller,
            spaces: spaces,
            switcher: switcher,
            store: store,
            summary: { [weak self] display, key in self?.menuBar.summary(display: display, key: key) ?? "" },
            showSettings: { [weak self] in self?.showSettings() },
            modeChanged: { [weak self] in self?.menuBar.refreshStatus() }
        )
    }

    private func palette() -> ActionPalettePanel {
        if actionPalette == nil { actionPalette = ActionPalettePanel() }
        return actionPalette!
    }

    /// `HotkeyAction.showActionPalette`: the palette for whatever window is focused, on
    /// the display owning the menu bar — or close it, if the chord came in while it was
    /// already up, whichever trigger had opened it.
    private func toggleActionPalette() {
        if palette().isShowing { return palette().hidePanel() }
        // Every row is labelled from the space list, and "you are here" on the wrong
        // desktop is exactly the kind of stale answer this re-read prevents.
        spaces.refresh()
        let display = controller.activeDisplay
        showPalette(
            display: display,
            key: display.map { spaces.currentKey(onDisplay: $0) },
            subject: controller.windowToCarry(),
            trigger: .shortcut
        )
    }

    /// Right-click on a tab: the same palette, acting on **that tab's window** rather
    /// than on whatever is focused, and describing **that tab's display**.
    ///
    /// The tab is deliberately not activated or raised — acting on a tab without
    /// switching to it is the point of the gesture. (A desktop move still raises the
    /// window, because it has to press that window's own title bar.)
    private func showActionPalette(forTab windowID: WindowID, onDisplayUUID displayUUID: String) {
        let panel = palette()
        // The same tab twice closes it, the way pressing a menu's title does; a
        // different tab re-shows it there.
        let sameTab = panel.isShowing && paletteSubjectID == windowID
        if panel.isShowing { panel.hidePanel() }
        if sameTab { return }
        // A panel that has not been repainted yet can hand back an id that is no longer
        // in any pane — the guard `activateTab` and `closeTab` both already make.
        guard let subject = controller.snapshot(of: windowID) else { return }
        spaces.refresh()
        let display = displays.display(uuid: displayUUID)
        showPalette(
            display: display,
            key: display.map { spaces.currentKey(onDisplay: $0) },
            subject: subject,
            trigger: .tabRightClick
        )
    }

    /// Build the palette's rows from the live model and show it.
    ///
    /// Every row calls an entry point that already exists, deliberately: the
    /// desktop rows go through `TabController`, the rest through the very same
    /// methods `MenuBarController` calls, so there is one implementation of "make
    /// this desktop native" and not two.
    ///
    /// - Parameters:
    ///   - display: the display every row is about — the menu-bar one for the chord,
    ///     the header's own for a right-clicked tab. It is passed on to the desktop
    ///     rows, so an index always counts along the desktops the user was shown.
    ///   - subject: the window every row acts on, resolved *before* the panel appears.
    ///     The palette takes focus, so re-resolving it afterwards could act on
    ///     something else — see `ActionPalettePanel`.
    ///   - trigger: which gesture summoned it. It decides the log line, and whether
    ///     `Close tab` is offered at all — see `PaletteBuilder.footer`.
    private func showPalette(
        display: DisplayInfo?,
        key: SpaceKey?,
        subject: WindowSnapshot?,
        trigger: PaletteTrigger
    ) {
        appLog(Log.app, "app", "action palette: \(trigger.logLabel) on \(subject?.label ?? "no window")")
        paletteSubjectID = subject?.windowID
        palette().show(
            paletteBuilder.content(display: display, key: key, subject: subject, trigger: trigger),
            on: display.flatMap(screen(for:))
        )
    }

    // MARK: - Windows

    private func showOnboarding() {
        if onboarding == nil {
            onboarding = OnboardingWindowController()
            // No system prompt: it only opened the pane we open here, and came up behind
            // onboarding. See `AXBridge.registerForTrust`.
            onboarding?.onRequestPermission = {
                AXBridge.registerForTrust()
                AXBridge.openAccessibilitySettings()
            }
            onboarding?.onDismiss = { [weak self] in self?.onboarding = nil }
        }
        onboarding?.show()
        // Again, for a permission taken away while running: this is how it comes back.
        if !AXBridge.isTrusted { startTrustPolling() }
    }

    private func showSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(store: store)
            settingsWindow?.onShowAbout = { [weak self] in self?.aboutBox.show() }
            settingsWindow?.onChange = { [weak self] in self?.applyConfiguration() }
            // Our chords are dispatched ahead of the key event, so recording one
            // that is already bound would fire its action instead of reaching the
            // recorder.
            settingsWindow?.onRecordingChanged = { [weak self] isRecording in
                guard let self else { return }
                isRecording ? hotkeys.suspend() : hotkeys.resume()
            }
            settingsWindow?.unavailableActions = { [weak self] in
                guard let self else { return [:] }
                var reasons: [HotkeyAction: String] = [:]
                for binding in hotkeys.conflicts {
                    reasons[binding.action] = "in use by another app"
                }
                for action in actionsLeftToMacOS {
                    reasons[action] = "handled by macOS itself"
                }
                return reasons
            }
        }
        settingsWindow?.show()
    }

    private func showDiagnostics() {
        if diagnosticsWindow == nil {
            diagnosticsWindow = TextWindowController(title: "Diagnostics", size: CGSize(width: 720, height: 560)) { [weak self] in
                self?.report.diagnosticsText() ?? ""
            }
        }
        diagnosticsWindow?.show()
    }

    private func showInspector() {
        if inspectorWindow == nil {
            // Sized so `DiagnosticsReport.inspectorWidth` columns of 11 pt monospace fit without
            // scrolling sideways — the text view itself never wraps.
            inspectorWindow = TextWindowController(title: "Window Inspector", size: CGSize(width: 1040, height: 700)) { [weak self] in
                self?.report.inspectorText() ?? ""
            }
        }
        inspectorWindow?.show()
    }

    // MARK: - Diagnostics text

    /// Built fresh per use: every value it prints is read at that moment.
    private var report: DiagnosticsReport {
        DiagnosticsReport(
            store: store,
            displays: displays,
            spaces: spaces,
            windows: windows,
            switcher: switcher,
            spaceMover: spaceMover,
            hotkeys: hotkeys,
            dragMonitor: dragMonitor,
            sleepWake: sleepWake,
            updates: updates,
            controller: controller,
            actionsLeftToMacOS: actionsLeftToMacOS
        )
    }
}
