import AppKit
import TabPanesCore
import TabPanesPlatform

/// The text of Diagnostics and of the Window Inspector, for the windows and for
/// `--diagnostics` / `--inspect`. Read-only: it reads every component and changes none.
struct DiagnosticsReport {
    let store: ConfigStore
    let displays: DisplayRegistry
    let spaces: SpaceRegistry
    let windows: WindowRegistry
    let switcher: SpaceSwitcher
    let spaceMover: WindowSpaceMover
    let hotkeys: HotkeyManager
    let dragMonitor: DragMonitor
    let sleepWake: SleepWakeMonitor
    let updates: UpdateChecker
    let controller: TabController
    /// Bindings deliberately not registered because macOS handles that chord itself —
    /// decided by `AppDelegate`, which registers the rest.
    let actionsLeftToMacOS: Set<HotkeyAction>


    /// Lists every private symbol and whether it resolved, so an OS update that
    /// breaks one shows up here instead of as mysterious misbehaviour.
    func diagnosticsText() -> String {
        var lines: [String] = []
        lines.append("TabPanes — diagnostics")
        lines.append(String(repeating: "─", count: 60))
        lines.append("  version            \(AppVersion.summary(infoDictionary: Bundle.main.infoDictionary))")
        lines.append("  update check       \(updates.status)")
        lines.append("")
        lines.append("permissions")
        lines.append("  accessibility      \(AXBridge.isTrusted ? "granted" : "NOT GRANTED")")
        lines.append("  screen recording   not requested by design (titles come from AX)")
        lines.append("")
        lines.append("private symbols")
        for record in PrivateSymbols.allRecords {
            lines.append("  \(record.resolved ? "✓" : "✗") \(record.name.padding(toLength: 38, withPad: " ", startingAt: 0)) \(record.framework)")
        }
        lines.append("  window id mapping  \(AXBridge.canMapWindowIDs ? "available" : "UNAVAILABLE — tabbing cannot work")")
        lines.append("  space enumeration  \(SkyLightBridge.shared.canEnumerateSpaces ? "available" : "unavailable — all spaces on a display share one config")")
        lines.append("")
        // Which display macOS says owns the menu bar. Keyboard actions act on it and
        // the status tooltip describes it, so when either names the wrong desktop this
        // is the line to read: open Diagnostics, focus a window on another display,
        // reopen it, and see whether this changed. It is a **known open question**
        // whether it tracks at all — see the spec on the status icon.
        lines.append("  active menu bar    \(spaces.activeDisplayResolution)")
        lines.append("")
        lines.append("spaces as enumerated (verifies the SkyLight dictionary keys parse)")
        let enumerated = SkyLightBridge.shared.managedDisplaySpaces()
        if enumerated.isEmpty {
            lines.append("  none returned — space enumeration is not working")
        }
        for entry in enumerated {
            let display = displays.display(skyLightIdentifier: entry.displayIdentifier)
            lines.append("  display \(display?.name ?? entry.displayIdentifier)")
            lines.append("    identifier       \(entry.displayIdentifier)")
            lines.append("    current space    \(entry.currentSpaceUUID.isEmpty ? "UNPARSED" : entry.currentSpaceUUID) (id \(entry.currentSpaceID))")
            lines.append("    spaces           \(entry.spaces.count) total, \(entry.userSpaces.count) desktop(s)")
            for (index, space) in entry.spaces.enumerated() {
                lines.append("      \(index + 1). id \(space.managedSpaceID) type \(space.type)"
                    + (space.isFullscreen ? " (fullscreen)" : "")
                    + (space.uuid == entry.currentSpaceUUID ? "  ← current" : "")
                    + "  \(space.uuid)")
            }
        }
        lines.append("")
        lines.append(switcher.diagnosticsSummary)
        lines.append("")
        lines.append("hotkeys")
        lines.append("  registered         \(hotkeys.activeBindings.count)")
        if hotkeys.conflicts.isEmpty {
            lines.append("  conflicts          none")
        } else {
            for binding in hotkeys.conflicts {
                lines.append("  ✗ \(binding.shortcutLabel) — \(binding.action) (already taken by another app)")
            }
        }
        for action in actionsLeftToMacOS.sorted(by: { $0.rawValue < $1.rawValue }) {
            lines.append("  – \(action) left to macOS: its chord is the OS's own “Move a space” shortcut")
        }
        lines.append("")
        lines.append("moving a window to another desktop")
        lines.append("  strategy           synthetic version of the gesture macOS supports:")
        lines.append("                     hold the window, post “Switch to Desktop N”, release")
        lines.append("  needs              a number bound to the target desktop; desktops with one:")
        lines.append("                     \(SpaceSwitcher.enabledDesktopShortcuts().sorted().map(String.init).joined(separator: ", "))")
        lines.append("  last outcome       \(spaceMover.lastOutcome)")
        lines.append("  private APIs       unusable, measured: CGSMoveWindowsToManagedSpace, its SLS")
        lines.append("                     twin, CGSAddWindowsToSpaces + CGSRemoveWindowsFromSpaces and")
        lines.append("                     CGSSpaceAddWindowsAndRemoveFromSpaces all return success and")
        lines.append("                     move nothing on a foreign window with SIP on. Window tags")
        lines.append("                     read back as zeroes, so sticky-then-switch is out too.")
        lines.append("")
        lines.append("sleep, lock and display settling")
        lines.append("  last system event  \(sleepWake.lastEvent)")
        lines.append("  state              \(controller.suspensionSummary ?? "running")")
        lines.append("  waiting for        \(controller.restoreBlocker ?? "nothing — ready")")
        lines.append("  settles after      \(Int(SuspensionGate.displaySettleInterval))s with no display change, then only")
        lines.append("                     once every display reports a current space")
        lines.append("  manual restore     offered after \(Int(SuspensionGate.restorePromptDelay))s; there is deliberately no")
        lines.append("                     timeout that resumes on its own")
        lines.append("  after a resume     membership follows geometry, not the emptiest column, for")
        lines.append("                     \(Int(SuspensionGate.restoreGracePeriod))s — macOS is still moving windows well after the")
        lines.append("                     displays go quiet"
            + (controller.restoreGraceRemaining.map { String(format: " (%.0fs left)", $0) } ?? ""))
        lines.append("  last re-home       \(controller.lastRehomeSummary)")
        lines.append("")
        lines.append("configuration")
        lines.append("  file               \(store.fileURL.path)")
        lines.append("  schema             \(store.configuration.schemaVersion)")
        lines.append("  dry run            \(store.configuration.dryRun ? "ON — nothing is being moved" : "off")")
        lines.append("  tab close buttons  \(store.configuration.showTabCloseButtons ? "on" : "off")")
        lines.append("  middle-click close \(store.configuration.closeTabOnMiddleClick ? "on" : "off")")
        lines.append("  open at login      \(LoginItem.summary)")
        if let warning = store.lastLoadWarning {
            lines.append("  warning            \(warning)")
        }
        lines.append("")
        lines.append("per-app framing quirks (learned at runtime)")
        let learned = controller.learnedStrategyReport()
        if learned.isEmpty {
            lines.append("  none — every app takes the default size-then-position order")
        } else {
            learned.forEach { lines.append("  · \($0)") }
        }
        let stubborn = controller.stubbornWindowReport()
        if stubborn.isEmpty {
            lines.append("  no window is currently refusing its frame")
        } else {
            lines.append("  still not filling their column (centred inside it instead):")
            stubborn.forEach { lines.append("  ! \($0)") }
        }
        lines.append("")
        lines.append("environment")
        lines.append("  displays           \(displays.displays.count)")
        lines.append("  drag to column     \(dragMonitor.isRunning ? "active" : "inactive (mouse tap not running)")")
        lines.append("")
        lines.append("recent log")
        lines.append(Log.recent.formatted.isEmpty ? "  (nothing yet)" : Log.recent.formatted)
        return lines.joined(separator: "\n")
    }

    /// How wide the inspector allows itself to be, in characters.
    ///
    /// One number for the section rules, the box art and the padded columns, so they
    /// cannot drift apart. Wider than the 76 it started at because nothing here wraps
    /// — `TextWindowController` gives the text view an unbounded container and a real
    /// horizontal scroller — so the only cost of width is window size, while the
    /// benefit is app names, subroles and pane labels that are not cut off.
    static let inspectorWidth = 120

    /// A section heading with a rule **above** it, so the break between sections is
    /// visible before the title rather than underlined after it. Every top-level
    /// section goes through this, including each display.
    private static func inspectorSection(_ title: String) -> [String] {
        ["", String(repeating: "─", count: inspectorWidth), title]
    }

    /// Live model dump: displays, spaces, the pane tree, and why each window is or
    /// is not tabbed. The read-only view of everything the app believes.
    func inspectorText() -> String {
        var lines: [String] = []
        // A snapshot, and it says so: the window has a Refresh button and no timer, so
        // claiming to be live would be a lie the reader could act on.
        lines.append("live model — a snapshot; press Refresh for the current state")
        lines.append(String(repeating: "═", count: Self.inspectorWidth))
        for display in displays.displays {
            let key = spaces.currentKey(onDisplay: display)
            let settings = store.configuration.settings(for: key)
            let index = spaces.currentUserSpaceIndex(onDisplay: display)
            // Which display owns the menu bar decides what a keyboard action targets,
            // so it is named here — it used to be implicit in there being exactly one
            // diagram, and the diagrams are per display now.
            var marks = display.isMain ? ["main"] : []
            if display.uuid == controller.activeDisplay?.uuid { marks.append("menu bar") }
            lines.append(contentsOf: Self.inspectorSection(
                "display \(display.name)\(marks.isEmpty ? "" : " (\(marks.joined(separator: ", ")))")"
            ))
            lines.append("  uuid             \(display.uuid)")
            lines.append("  visible frame    \(display.visibleFrame.debugLabel)  (AX coordinates)")
            lines.append("  space            \(index.map { "desktop \($0)" } ?? "unknown") of \(spaces.userSpaceCount(onDisplay: display))"
                + (controller.status(on: display, key: key) == .fullscreen ? " — FULLSCREEN, left alone" : ""))
            lines.append("  space uuid       \(key.spaceUUID)")
            lines.append("  mode             \(settings.mode.rawValue), \(controller.topLevelColumnCount(for: key)) column(s)")

            if let stacks = controller.stacks(for: key) {
                lines.append("  tree             \(Self.treeSummary(stacks.tree))")
            }
            // The shape, before the rects that spell it out. One diagram per display,
            // each of its own current Mission Control space — the only desktop of that
            // display we can see the windows of.
            lines.append(contentsOf: paneDiagram(for: key))
            if let (stacks, layout) = controller.managed(key) {
                for pane in layout.panes {
                    let number = stacks.paneNumber(of: pane.paneID).map(String.init) ?? "?"
                    lines.append("  pane \(number) [\(pane.paneID)]  \(pane.rect.debugLabel)  windows share \(pane.windowFrame.debugLabel)")
                    if pane.windows.isEmpty {
                        lines.append("      (empty)")
                    }
                    for (tab, windowID) in pane.windows.enumerated() {
                        let snapshot = windows.snapshot(of: windowID)
                        let marker = stacks.activeWindow(inPane: pane.paneID) == windowID ? "▶" : " "
                        lines.append("    \(marker) tab \(tab + 1)  \(WindowNaming.label(id: windowID, appName: snapshot?.appName ?? "?")) — \(snapshot?.title ?? "")")
                    }
                }
            }
        }

        lines.append(contentsOf: Self.inspectorSection("windows on the current space"))
        // The space of the display owning the menu bar: the one a keyboard action
        // targets, and the one a `P3 tab 1/2` locator means unless it says otherwise.
        let menuBarKey = controller.activeKey
        // The display is named only when the window is *not* on the menu bar display's
        // space, so the common case stays short — and with a diagram per display, the
        // name says which one to read.
        func elsewhere(_ key: SpaceKey) -> String {
            key == menuBarKey ? "" : " · \(displays.display(uuid: key.displayUUID)?.name ?? key.displayUUID)"
        }
        for entry in controller.classificationReport() {
            let status: String
            switch entry.classification {
            case .tabEligible:
                // Where it actually is, which is the question the diagrams above raise
                // and this list used to leave unanswered.
                guard let location = controller.paneLocation(of: entry.snapshot.windowID) else {
                    status = "tabbable — in no pane yet"
                    break
                }
                status = "tabbable — \(location.locator)\(elsewhere(location.key))"
            case .floating(let reason):
                // A pane member holding its tab while a dialog flips its attributes:
                // the raw classification says floating, the diagram and the header say
                // P1. Say both, or the report contradicts itself in a bug report.
                // The other member that reads as floating is a floating tab.
                if let location = controller.paneLocation(of: entry.snapshot.windowID) {
                    let kind = controller.isHoldingTab(entry.snapshot.windowID)
                        ? "tabbable (held — reads as \(reason))"
                        : "floating tab (\(reason))"
                    status = "\(kind) — \(location.locator)\(elsewhere(location.key))"
                } else {
                    status = "floating — \(reason)"
                }
            }
            // `padding(toLength:)` truncates as well as pads, so these widths are
            // maximums: an app name or subrole longer than its column is cut. Widened
            // from 20 because "Brave Browser Beta" and `AXStandardWindow` both lost
            // characters there, and the whole point of the column is to be read.
            lines.append("  #\(String(entry.snapshot.windowID).padding(toLength: 8, withPad: " ", startingAt: 0)) "
                + entry.snapshot.appName.padding(toLength: 28, withPad: " ", startingAt: 0)
                + " \(entry.snapshot.subrole.isEmpty ? "(no subrole)" : entry.snapshot.subrole)".padding(toLength: 24, withPad: " ", startingAt: 0)
                + " \(status)")
            if !entry.snapshot.title.isEmpty {
                // Indented to the app-name column, so a title reads as a continuation
                // of its own row rather than as a new one.
                lines.append("            \(entry.snapshot.title)")
            }
            if let element = windows.windows[entry.snapshot.windowID]?.element {
                lines.append("            ax: \(Self.axTraits(of: element))")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The attributes that could tell a document window from a dialog when the
    /// subrole lies — read live, here only, never on the refresh path.
    ///
    /// Added 2026-12-05 for IntelliJ, which reported its *Run/Debug Configurations*
    /// dialog as `AXStandardWindow` (so it was tabbed) and, while that dialog was up,
    /// its project window as `AXDialog` (so it floated). Which of these differ between
    /// the two is a measurement, not something to guess: a rule chosen wrongly floats
    /// every window the app has.
    ///
    /// Buttons read `name` when present and enabled, `name-` when present but
    /// disabled, and are omitted when absent.
    static func axTraits(of element: AXUIElement) -> String {
        func flag(_ attribute: String) -> String {
            AXBridge.bool(element, attribute).map { $0 ? "yes" : "no" } ?? "—"
        }
        let buttons = [
            ("close", kAXCloseButtonAttribute as String),
            ("min", kAXMinimizeButtonAttribute as String),
            ("zoom", kAXZoomButtonAttribute as String),
            ("full", "AXFullScreenButton"),
        ].compactMap { name, attribute -> String? in
            guard let button = AXBridge.element(element, attribute) else { return nil }
            return AXBridge.bool(button, kAXEnabledAttribute as String) == false ? "\(name)-" : name
        }
        var parts = [
            "modal=\(flag(kAXModalAttribute as String))",
            "main=\(flag(kAXMainAttribute as String))",
            "buttons=\(buttons.isEmpty ? "none" : buttons.joined(separator: ","))",
        ]
        if let document = AXBridge.string(element, kAXDocumentAttribute as String), !document.isEmpty {
            parts.append("document=\((document as NSString).lastPathComponent)")
        }
        if let identifier = AXBridge.string(element, kAXIdentifierAttribute as String), !identifier.isEmpty {
            parts.append("id=\(identifier)")
        }
        if let parent = AXBridge.element(element, kAXParentAttribute as String),
           let role = AXBridge.string(parent, kAXRoleAttribute as String) {
            parts.append("parent=\(role)")
        }
        return parts.joined(separator: " ")
    }

    /// Box art of one space's pane tree, drawn inside that display's own section.
    ///
    /// One per display, each of its **current** Mission Control space: that is the
    /// only desktop of a display whose windows are in the on-screen list at all
    /// (`CGWindowListCopyWindowInfo(.optionOnScreenOnly)` is per space), so it is the
    /// only one whose tab labels could be truthful. It answers "what am I looking at
    /// over there", which the one-line tree summary makes you decode.
    ///
    /// Gated on the *layout*, not on the stacks: membership deliberately outlives a
    /// switch to native mode, so a space with panes in the model but no layout is one
    /// we are leaving alone, and drawing its old shape would be a lie.
    ///
    /// `P1`…`Pn` number the panes in reading order, matching the `pane N` lines that
    /// follow, the `P1 tab 1/2` locators below, and the `pane N of M` log lines.
    private func paneDiagram(for key: SpaceKey) -> [String] {
        guard let stacks = controller.managed(key)?.stacks else {
            return ["  layout           native or fullscreen — no panes here"]
        }

        var labels: [PaneID: [String]] = [:]
        for (number, pane) in stacks.numberedPanes {
            var label = [PaneNaming.tag(number), PaneNaming.tabCount(stacks.windows(inPane: pane).count)]
            if let active = stacks.activeWindow(inPane: pane) {
                label.append("▶ \(windows.snapshot(of: active)?.appName ?? "#\(active)")")
            }
            labels[pane] = label
        }
        // Two columns narrower than the section rules, because every line is indented
        // by two to sit under its heading.
        return [""] + PaneDiagram
            .render(stacks.tree, labels: labels, width: Self.inspectorWidth - 2)
            .map { "  \($0)" } + [""]
    }

    /// The tiling tree on one line, so the shape is legible next to the pane list:
    /// `[1 | (2 / 3)]` is a column beside a column split into two rows. Panes are
    /// numbered by their place in reading order, matching the `pane N` lines below.
    private static func treeSummary(_ tree: PaneNode, counter: Counter = Counter()) -> String {
        switch tree {
        case .leaf:
            counter.value += 1
            return "\(counter.value)"
        case .split(let axis, let fractions, let children):
            let separator = axis == .horizontal ? " | " : " / "
            let parts = children.enumerated().map { index, child in
                let share = Int((fractions.indices.contains(index) ? fractions[index] : 0) * 100)
                return "\(treeSummary(child, counter: counter)):\(share)%"
            }
            return "[" + parts.joined(separator: separator) + "]"
        }
    }

    /// A reference box, so the recursive walk can number leaves in one pass.
    private final class Counter {
        var value = 0
    }
}
