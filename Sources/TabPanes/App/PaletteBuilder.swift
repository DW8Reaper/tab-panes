import AppKit
import TabPanesCore

/// Which gesture summoned the palette.
///
/// It is not only a log label: `Close tab` is offered **on the right-click path alone**.
/// That is deliberately *not* data-driven, unlike every other row here — the row was
/// data-driven first, appearing whenever the subject happened to be a tab. The
/// distinction that matters is not whether the window is a tab but whether the user
/// **pointed at one**: right-clicking a tab makes "close tab" mean the thing under the
/// pointer, while the same row summoned by a chord means "close whatever I last
/// focused", which is a destructive action aimed by inference.
enum PaletteTrigger {
    case shortcut
    case tabRightClick

    var logLabel: String {
        switch self {
        case .shortcut: return "shortcut"
        case .tabRightClick: return "tab right-click"
        }
    }
}

/// What the action palette shows: its header, the rail of destination lists and the
/// control strip, built from the live model each time it opens.
///
/// Every row calls an entry point that already exists, deliberately: the desktop rows
/// go through `TabController`, the rest through the very same methods
/// `MenuBarController` calls, so there is one implementation of "make this desktop
/// native" and not two. Showing, hiding and the toggle rules stay with `AppDelegate`.
struct PaletteBuilder {
    let controller: TabController
    let spaces: SpaceRegistry
    let switcher: SpaceSwitcher
    let store: ConfigStore
    /// The status menu's own wording for a display's current space.
    let summary: (DisplayInfo?, SpaceKey?) -> String
    let showSettings: () -> Void
    /// The layout strip changed a desktop's mode; the status item reflects it.
    let modeChanged: () -> Void

    func content(display: DisplayInfo?, key: SpaceKey?, subject: WindowSnapshot?, trigger: PaletteTrigger) -> PaletteContent {
        PaletteContent(
            icon: subject.flatMap { controller.appIcon(for: $0) },
            title: subject?.qualifiedTitle ?? "No window in focus",
            subtitle: subtitle(display: display, key: key, carried: subject),
            groups: groups(display: display, key: key, carried: subject),
            footer: footer(key: key, carried: subject, canCloseTab: trigger == .tabRightClick)
        )
    }

    /// The space and the display, the way the status menu names them — plus **where the
    /// subject sits in it**, which is new and is what a right-click most wants confirmed:
    /// you pressed a tab, and this says which one it took.
    private func subtitle(display: DisplayInfo?, key: SpaceKey?, carried: WindowSnapshot?) -> String {
        let space = summary(display, key)
        guard let carried, let location = controller.paneLocation(of: carried.windowID),
              location.key == key else { return space }
        return "\(space) · \(location.summary)"
    }

    /// The rail: **only the things that have a list.** A rail entry with nothing to show
    /// beside it would select to a blank pane, which is the one failure mode a
    /// master/detail layout has — so Layout, Close tab, Settings and Quit are not here.
    /// They are in `footer`.
    ///
    /// An empty result is a real case, not a bug: a native desktop on a display we cannot
    /// resolve has no destinations at all, and the panel then draws its header and the
    /// control strip with no split between them.
    private func groups(
        display: DisplayInfo?,
        key: SpaceKey?,
        carried: WindowSnapshot?
    ) -> [PaletteRow] {
        var groups: [PaletteRow] = []

        // The rail label is short because the rail is 162 pt; the *heading* over the list
        // says it in full. And the two desktop entries deliberately share no wording —
        // "Send window to" against "Switch desktop" — because as "Move window to desktop"
        // and "Switch to desktop" they were one word apart, adjacent, and the difference
        // between them (whether the window comes along) is the most important distinction
        // in this panel.
        let moveRows = desktopRows(display: display, carrying: carried)
        if !moveRows.isEmpty {
            groups.append(group(
                "Send window to",
                listTitle: "Send this window to desktop",
                symbol: "arrow.right.to.line",
                rows: moveRows
            ))
        }
        let switching = switchRows(display: display)
        if !switching.isEmpty {
            groups.append(group(
                "Switch desktop",
                listTitle: "Switch to desktop",
                symbol: "square.on.square",
                rows: switching
            ))
        }
        if let panes = paneRows(key: key, carried: carried), !panes.isEmpty {
            groups.append(group(
                "Move to pane",
                listTitle: "Move this window to pane",
                symbol: "rectangle.split.2x1",
                rows: panes
            ))
        }
        return groups
    }

    /// The control strip. One click each, no destination — which is exactly why they are
    /// not in the rail.
    ///
    /// **Layout is first and keeps its label**, because a strip is where a control belongs:
    /// as a row among rows it was the only one that neither highlighted nor opened
    /// anything, which reads as broken. Here it reads as what it is. The actions are pushed
    /// to the trailing edge behind it, where a hand looks for a button.
    ///
    /// Every item keeps its **words**. Bare icons would be shorter, but an icon whose only
    /// name is a tooltip is the bet that already failed for the pane-header buttons — and
    /// `HeaderTooltipPanel` sits *below* this panel's level, so a tooltip here would be
    /// drawn behind the thing that summoned it.
    private func footer(
        key: SpaceKey?,
        carried: WindowSnapshot?,
        canCloseTab: Bool
    ) -> [PaletteRow] {
        var footer: [PaletteRow] = [layoutRow(key: key)]
        if canCloseTab, let close = closeTabRow(carried: carried) { footer.append(close) }
        var settings = PaletteRow(title: "Settings…", symbol: "gearshape")
        settings.action = showSettings
        footer.append(settings)
        // "Quit" rather than "Quit TabPanes": in a strip inside our own panel
        // there is nothing else it could be quitting, and the long form set the panel's
        // minimum width for no gain.
        var quit = PaletteRow(title: "Quit", symbol: "power")
        quit.action = { NSApp.terminate(nil) }
        footer.append(quit)
        return footer
    }

    /// A rail entry. Disabled when every row inside it is — there is nothing to choose
    /// there, and finding that out should not take a keystroke.
    ///
    /// It carries **no count**, unlike the version that opened a submenu: the list is drawn
    /// beside it, so "6 desktops" is a label describing something already on screen.
    private func group(_ title: String, listTitle: String, symbol: String, rows: [PaletteRow]) -> PaletteRow {
        var row = PaletteRow(title: title, symbol: symbol)
        row.isEnabled = rows.contains(where: \.isEnabled)
        row.children = rows
        row.listTitle = listTitle
        return row
    }

    /// The desktops both lists offer — see `DesktopListing` for the rule, which is the
    /// "Switch to Desktop N" shortcut. Read every time the palette is built, so a
    /// shortcut enabled in System Settings appears with no relaunch.
    ///
    /// One row per listed desktop, made by `makeRow`, then the single disabled row that
    /// names every desktop it cannot reach. Each list adds only its own state and action;
    /// the listing, the digit badge and the collapsed row are shared, so the two lists
    /// cannot disagree about which desktops exist.
    private func desktopList(
        on display: DisplayInfo?,
        symbol: String,
        makeRow: (_ index: Int, _ isCurrent: Bool, _ row: inout PaletteRow) -> Void
    ) -> [PaletteRow] {
        guard let display else { return [] }
        let current = spaces.currentUserSpaceIndex(onDisplay: display)
        let listing = DesktopListing(
            count: spaces.userSpaceCount(onDisplay: display),
            current: current,
            hasShortcut: { SpaceSwitcher.desktopShortcut($0) != nil }
        )
        guard !listing.listed.isEmpty else { return [] }
        var rows: [PaletteRow] = listing.listed.map { index in
            var row = PaletteRow(title: "Desktop \(index)", symbol: symbol)
            row.digit = PaletteNumbering.digit(index)
            makeRow(index, index == current, &row)
            return row
        }
        if let title = listing.unreachableTitle {
            var row = PaletteRow(title: title, symbol: symbol, detail: "no shortcut")
            row.isEnabled = false
            row.help = "\(listing.unreachable.count == 1 ? "this desktop has" : "these desktops have") no "
                + "“Switch to Desktop N” shortcut enabled in System Settings → Keyboard → Keyboard "
                + "Shortcuts → Mission Control. That one keystroke is how this app both switches "
                + "desktops and carries a window to one, so without it there is nothing to offer. "
                + "Enable it and it appears here immediately — no relaunch."
            rows.append(row)
        }
        return rows
    }

    /// Every desktop a window can be sent to.
    private func desktopRows(display: DisplayInfo?, carrying carried: WindowSnapshot?) -> [PaletteRow] {
        desktopList(on: display, symbol: "arrow.right.to.line") { index, isCurrent, row in
            if controller.isSuspended {
                row.markPaused(controller.suspensionSummary)
            } else if isCurrent {
                row.disable("you are here")
            } else if carried == nil {
                row.disable("no window to move")
            }
            row.action = { [controller] in
                // The palette is already hidden by the time this runs, and the next
                // runloop turn is what puts it off screen for real:
                // `WindowSpaceMover.safeGrabPoint` refuses any point covered by one
                // of our own panels, and a centred palette sits over exactly the
                // title bar it is about to grab.
                //
                // The window is passed explicitly, not re-resolved: the palette named
                // it in its header, and our own panel has been frontmost in between.
                // So is the display — `index` counts along the desktops *these rows*
                // were built from, which for a right-clicked tab is the display that
                // header is on and not the one owning the menu bar.
                DispatchQueue.main.async {
                    controller.moveFocusedWindow(
                        toDesktop: index,
                        carrying: carried?.windowID,
                        on: display
                    )
                }
            }
        }
    }

    /// The same desktops, without the window.
    ///
    /// **The two lists agree on which desktops exist** — they did not, once: this one
    /// kept a desktop with no shortcut *live*, since `SpaceSwitcher.perform` can still
    /// walk there with "Move left/right a space" one animated transition at a time. Given
    /// up deliberately: two lists differing on whether desktop 6 exists reads as one of
    /// them being broken, and a walk to desktop 8 from desktop 2 is about 2.7 s, which is
    /// not what a named destination in a menu should mean. `⌃←/→` still steps.
    ///
    /// No pause check, deliberately: switching desktops touches no window of ours.
    private func switchRows(display: DisplayInfo?) -> [PaletteRow] {
        desktopList(on: display, symbol: "square.on.square") { index, isCurrent, row in
            row.isChecked = isCurrent
            if isCurrent { row.disable("you are here") }
            row.action = { [switcher] in
                guard let display else { return }
                switcher.switchToUserSpace(index: index, on: display)
            }
        }
    }

    /// One row per pane of the desktop in front, so a window can be sent to a named
    /// pane instead of walked there one step at a time with `⌃⌥⇧←/→`.
    ///
    /// Numbered in reading order, the `P1`…`Pn` numbering `--inspect`, the drop zones
    /// and the log lines all share. Nil rather than empty on a native or fullscreen
    /// space: there are no panes to name, and an empty section is not drawn.
    private func paneRows(key: SpaceKey?, carried: WindowSnapshot?) -> [PaletteRow]? {
        guard let key, let stacks = controller.managed(key)?.stacks else { return nil }
        let location = carried.flatMap { controller.paneLocation(of: $0.windowID) }
        return stacks.numberedPanes.map { number, paneID in
            var row = PaletteRow(
                title: PaneNaming.title(number),
                symbol: "rectangle.split.2x1",
                detail: PaneNaming.tabCount(stacks.windows(inPane: paneID).count)
            )
            row.digit = PaletteNumbering.digit(number)
            if controller.isSuspended {
                row.markPaused(controller.suspensionSummary)
            } else if carried == nil {
                row.disable("no window to move")
            } else if location?.paneID == paneID {
                row.disable("you are here")
            }
            row.action = { [controller] in
                guard let windowID = carried?.windowID else { return }
                controller.assign(windowID, toPane: paneID, key: key, source: "palette")
            }
            return row
        }
    }

    /// Close the subject's window — the palette's counterpart to a middle-click on a
    /// tab, and the reason `closeTabOnMiddleClick` had to move to that gesture's own
    /// call site: a row that silently does nothing because of a preference about a
    /// different gesture is the worst kind of dead menu item.
    ///
    /// **Only the caller decides whether this appears** — `footer`, on the
    /// right-click path. There is deliberately no test of the model here any more.
    ///
    /// It carried a `paneLocation` + `layout` guard from when its presence was data-driven,
    /// and that guard became not just redundant but wrong-headed once the trigger decided
    /// presence: its only possible effect is to *withhold* a row the user asked for by
    /// pointing at a tab. And it is the wrong instrument for what it was testing — the
    /// click came from a tab bar, so the subject is a tab by construction, while
    /// `paneLocation` searches every space and would resolve a window id lingering in some
    /// other space's stacks to that space, whose layout may well be nil.
    ///
    /// `TabController.closeTab` makes the real check at the point of action, which is the
    /// right place for it: a stale id gets refused there without a menu row having to
    /// vanish in order to say so.
    ///
    /// No digit badge — digits belong to the list, and this is in the strip. It does get a
    /// red glyph: a destructive action should read as one before it is hovered.
    private func closeTabRow(carried: WindowSnapshot?) -> PaletteRow? {
        guard let carried else { return nil }
        var row = PaletteRow(title: "Close tab", symbol: "xmark")
        row.help = "presses the window's own close button, so \(carried.appName) runs its normal "
            + "close handling — it may put up a save sheet, which can still be cancelled. The tab "
            + "stays until the window really goes"
        if controller.isSuspended {
            row.markPaused(controller.suspensionSummary)
        }
        row.action = { [controller] in
            controller.closeTab(carried.windowID)
        }
        return row
    }

    /// The desktop's mode, as a **button strip** rather than two rows with a checkmark:
    /// tabbed and native are one question with two answers, and asking it once with the
    /// answer visible is both a row shorter and easier to read than two rows where the
    /// state is a tick you have to find.
    private func layoutRow(key: SpaceKey?) -> PaletteRow {
        let modes: [SpaceMode] = [.tabbed, .native]
        let mode = key.map { store.configuration.settings(for: $0).mode } ?? .native

        // **No label beside the segments.** `Tabbed | Native` names itself, and dropping the
        // word is what let the whole strip fit on one line — with it, four items wanted
        // ~492 pt of a 450 pt strip. The glyph stays, and `help` carries the sentence.
        var layout = PaletteRow(title: "", symbol: "rectangle.split.3x1")
        layout.help = "whether this desktop is laid out in panes with tab bars, or left "
            + "exactly as macOS arranges it"
        layout.isEnabled = key != nil
        layout.segments = PaletteSegments(
            labels: ["Tabbed", "Native"],
            selected: modes.firstIndex(of: mode) ?? 0
        ) { [controller, modeChanged] index in
            guard let key, modes.indices.contains(index) else { return }
            controller.setMode(modes[index], for: key)
            modeChanged()
        }
        return layout
    }
}
