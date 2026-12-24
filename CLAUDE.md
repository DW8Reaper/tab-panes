# TabPanes — working notes

macOS menu-bar agent (Swift + AppKit, SwiftPM) that adds tiled panes and tab bars on
top of **real Mission Control Spaces**. Each Space, per display, is either
`native` (completely untouched) or `tabbed` with a **recursive tree of panes** —
any pane splits into columns or rows, from buttons on its own header. Caps are per
split: ≤ 4 columns side by side, ≤ 3 rows stacked.

`specs/tab-panes.md` is the design document and the record of every
measured finding. **Keep it current** — when a decision changes or a per-app quirk
is discovered, update the spec in the same commit as the code.

## Commands

```bash
swift build                          # app + core
swift test                           # pure core only — no desktop or permission needed
./scripts/build-app.sh               # release .app into dist/
./scripts/build-app.sh --debug --run # debug build, relaunch
./scripts/build-app.sh --icon        # re-render the app icon first
./scripts/build-app.sh --install     # release, then into /Applications (refuses --debug)
./scripts/build-app.sh --dmg         # release, then the drag-to-install .dmg (refuses --debug)
./scripts/build-app.sh --notarize    # --dmg, then notarize + staple (needs NOTARY_PROFILE creds)

./.build/debug/TabPanes --diagnostics  # private symbols, spaces, health (no permission needed)
./.build/debug/TabPanes --inspect      # live window model, read-only (needs Accessibility)

swift build --product StackSpike
./.build/debug/StackSpike list                    # every window + subrole + state
./.build/debug/StackSpike stack "App A" "App B"   # stacking/latency/occlusion measurement
./.build/debug/StackSpike probe Firefox           # which resize sequence an app accepts

# What the running app actually did. `--info` is REQUIRED: appLog logs at info
# level, which is memory-only, so without it `log show` returns nothing and the
# app looks silent. This is the single most useful debugging tool here — it is how
# the space-switching and hotkey bugs were found.
/usr/bin/log show --last 10m --info --predicate 'subsystem == "com.mangledbits.tabpanes"' --style compact
/usr/bin/log stream --level info --predicate 'subsystem == "com.mangledbits.tabpanes"'
```

Every hotkey firing is logged (`hotkey → focusTabLeft`), which is what separates
"the chord never reached us" from "the action ran and did nothing" — most of the
work in diagnosing a shortcut. Note plain `log` may resolve to something else in an
interactive shell; use the absolute path.

**Every change to the tab model is logged too**, for the same reason and in the same
shape — `#1373 cmux` (an id cannot be recognised, a name cannot be correlated with
`--inspect`) plus `pane N of M`, the numbering the diagram and the locators share:

| | |
|---|---|
| `tab bar click:` / `tab overflow menu:` / `menu:` / `focus right:` | a tab switch, naming the tab it replaced — the *source* matters because five different paths reach `activateTab` and a log cannot otherwise tell them apart |
| `move right:` | carrying a window along the order, naming the pane it left and the one it joined — the same pane twice means a reorder *within* a pane, which is otherwise indistinguishable from nothing happening |
| `drop:` / `palette:` / `tab drag:` / `arrived from another desktop:` | one line per membership change, whichever of them did it (`assign`); a tab drag adds the landing position (`tab 2 of 3`), and logs its pick-up, a drop where it was, and a drop off the layout |
| `floating menu:` | an app's untabbed windows brought forward from the header's floating-apps button, and how many windows — or that it has none left on this desktop |
| `pane focus:` | a header click, and which window it raised, or that the pane was empty |
| `close tab:` | the close button was pressed. The tab deliberately survives until the window really goes, so the *absence* of a later disappearance is how a cancelled save sheet is told from a lost window |
| `focus followed:` | Cmd-Tab and friends — the model following the screen. Logged only when something changed, so switching back and forth does not fill the tail |
| `action palette:` | which of its two triggers opened it (`shortcut` / `tab right-click`) and the window every row will act on. The panel looks identical either way, and the two resolve their subject differently |

Both halves of that shape have one source each: `WindowNaming.label` (`#1373 cmux`) and
`ColumnStacks.logLabel(of:)` (`pane N of M`), with `PaneNaming` and `PaneLocation` in
`TabPanesCore` holding every other spelling of the same number — `Pane 3`, `P3`, `P3 tab 1/2`,
`pane 3, tab 1 of 2`. Write a pane or window into a log line or a menu through those, never
by hand: the `+ 1` lives in one file.

The end of a directional walk logs its own refusal (`is at the right end of the tab
order, and there is no display to the right`), because a beep with nothing in the log
reads as a dropped keystroke.

The in-app tail pads `[category]` to a fixed width (`RecentLog.categoryColumn`) so
every message starts at the same column in the monospaced panel. `padding(toLength:)`
truncates as well as pads, so a category longer than that is *cut* — `LogTests` guards
both halves.

SwiftPM cannot build app bundles; `scripts/build-app.sh` wraps the executable with
an `Info.plist` (`LSUIElement`, version from the one-line `VERSION` file at the root), copies in `Resources/AppIcon.icns` and ad-hoc signs
it. `--install` copies the result to `/Applications` and **refuses a debug build**:
that copy is the one granted Accessibility and launched at login, and a debug build
there is a slower app that looks exactly like the real one. It kills the running app
first (replacing a live bundle leaves the process running from files that are gone),
uses `ditto` rather than `cp -R` so the code signature and extended attributes
survive, and `--run` then opens the *installed* copy — launching `dist/` alongside it
would leave two bundles with the same bundle id fighting over the same hotkeys and
config file. `--dmg` is the same release build packaged by `scripts/make-dmg.sh` — Finder
lays out the window over AppleScript, and the volume icon goes on *after* that, because
Finder deletes it when it opens the volume; see the spec's *Distribution*. `SIGN_IDENTITY`
defaults to the keychain's Developer ID Application identity (hardened runtime, secure
timestamp), ad-hoc only without one; `--notarize` is `--dmg` plus `notarytool` and
stapling, using the keychain profile `NOTARY_PROFILE` (default `passwords-notary`). The icon is **drawn, not stored** — `scripts/make-icon.swift` renders every size
in the iconset at its native pixel dimensions rather than downsampling one large
image, and drops detail that cannot survive below 128 pt. The `.icns` is committed
so a normal build needs no rendering step; edit the script and pass `--icon`.
Being an `LSUIElement` agent there is no Dock icon, but Finder, the About box and —
the one that matters — System Settings › Privacy & Security › Accessibility all
show it, and the user has to recognise it there to grant permission. Ad-hoc signatures change
identity every build, so macOS re-prompts for Accessibility; a Developer ID (or a
self-signed certificate) keeps the grant across rebuilds.

## The one invariant

**Every window in a pane gets the identical frame. A tab switch changes z-order
only — it never moves or resizes anything.**

This is the entire reason the app exists. Moving inactive windows offscreen, the usual
way to simulate tabs, loses occlusion-driven rendering, and Firefox,
Electron and JetBrains apps then stop painting or repaint wrongly. Covered windows
here are merely occluded, which is the ordinary everyday macOS case.

Measured, not assumed: 100 switches between two fully-occluding IntelliJ windows —
0 failed raises, 22.3 ms median, no self-inflicted re-layout, no blank frames.

Consequences to respect:
- `Placement.apply` (frames) and `Placement.raise` (z-order) stay separate. Never
  make a tab switch touch geometry.
- A window too small for its pane is **centred** in it, not top-left aligned, so
  it stays wholly inside the pane and full-size pane-mates still occlude it
  completely.

**The one user-initiated exception.** A window the user resizes by hand inside its
pane is marked in `Placement.manuallySized` and skipped by `setFrame`, so the
size survives the next refresh instead of snapping back. A window made *larger*
than its pane is then no longer fully occluded and will peek out from behind the
active tab. That is deliberate and visible, and **refit is its repair** — the button
on the pane header, or "Refit all windows" in the status menu. The invariant
itself, that *we* never move a window on a tab switch, is untouched. Marks are
session-only and never persisted.

## Concurrency (Swift 6)

Every target builds in **Swift 6 language mode with no warnings**; keep it that way. The
app and StackSpike are **main-actor by default** (`defaultIsolation(MainActor.self)` in
`Package.swift`), because every callback they receive — AX observers, the event tap,
Carbon hotkeys, notifications — arrives on the main run loop. TabPanesCore and TabPanesPlatform
stay nonisolated, except the `Debouncer` family, which is `@MainActor`.

- **A wait is an `await`, not a timer.** `Debouncer` for "do this once things go quiet",
  `RepeatingTask` for a poll, and inline `try? await Task.sleep` inside a sequence — the
  desktop move and the space switch are each one `async` function read top to bottom. A
  `Timer` block is `@Sendable` and nonisolated, so it cannot legally touch the state its
  work changes; that is why they went.
- **C callbacks assert the main actor** with `MainActor.assumeIsolated` — the AX
  observer, the event tap and the Carbon handler. They do run on main (we add their
  sources to the main run loop), but a C function pointer carries no isolation, and the
  assertion turns a wrong assumption into a crash at the call rather than a race.
- **`DispatchQueue.main.async` survives in exactly two places**, both deliberate
  next-turn deferrals out of event handling (the quit confirmation, the palette's move),
  plus `SleepWakeMonitor`'s hand-off. Do not convert them to `Task {}` blindly: the point
  there is leaving the current event, not waiting.
- A `deinit` that tears down main-actor state is `isolated deinit`.

## Hard constraints

| | |
|---|---|
| **Accessibility only** | Window titles come from AX `kAXTitleAttribute`, never `kCGWindowName`. Do not introduce anything requiring Screen Recording. |
| **SIP stays enabled** | No scripting addition, no injection, no sudoers, no reduced security. |
| **Private symbols via `dlsym`** | Every one resolved through `PrivateSymbols.resolve`, every call site has a fallback, all listed in Diagnostics. A missing symbol must degrade, never crash. |
| **The event tap never consumes** | `DragMonitor` is listen-only and always returns the event unmodified. |

## Layout

```
Sources/TabPanesCore/       pure, AppKit-free, fully unit-tested
  Geometry/CGRect+Geometry  approximate equality, area, centre, union — the one copy
  Geometry/DisplayNeighbours the display to the left/right, by the System Settings arrangement
  Layout/PaneTree           PaneID, PaneNode, PaneAxis + the three structural edits
  Layout/PaneDiagram        the tree as box art, for --inspect (pure, tested)
  Layout/LayoutEngine       recursive pane geometry (the only real maths)
  Layout/SpaceConfig        SpaceKey, SpaceSettings, PersistedPane, ColumnStacks
  Layout/SpaceStatus        native / fullscreen / tabbed — "is this space ours", once
  Layout/SpaceModel         membership, focus and claims for every space, and the rules
                            for changing them
  Layout/MembershipRestore  durable identity <-> live window ids, per leaf
  Layout/MembershipRehome   nearest-pane membership after the displays come back
  Model/WindowClassifier    tabbable vs floating, with reasons
  Model/WindowSnapshot      AppKit-free window description
  Model/WindowNaming        every way a window is named: tab, menu title, log label
  Model/LoginItemEligibility which copy of the app may open at login (Applications only)
  Model/AccessibilityPane   the permission pane's name per macOS — renamed on 27
  Model/ReleaseVersion      a release number, compared numerically; read from GitHub's reply
  Model/AppVersion          the bundle's version for Diagnostics, or why there is none
  Layout/TabStrip           which tabs a header draws, how wide, and which overflow
  Layout/TabSlots           the gaps between drawn tabs, as a dragged one sees them
  Layout/PaneLocation       pane numbering and every label built from it
  Model/HotkeyAction        the actions, default bindings, and CarbonModifiers — the one
                            ⌃⌥⇧⌘ table every Carbon/Quartz/AppKit conversion and label reads
  Model/SymbolicHotkeys     parsing macOS's own Mission Control shortcuts (ids, chords)
  Persistence/ConfigStore   JSON, atomic write, lenient decode, migration
  Support/Debouncer         the one restartable delay (settle, coalesce, persist) and
                            RepeatingTask, the one poll — main-actor Tasks, not Timers

Sources/TabPanesPlatform/   AppKit allowed; shared by the app and StackSpike, `package` access
  AXBridge                  all AX reads/writes
  PrivateSymbols            dlsym resolution, recorded for Diagnostics
  SyntheticInput            every synthetic key and mouse event, marked
  OnScreenWindows           the window server's on-screen list (per space!), the one parse

Sources/TabPanes/
  Platform/SkyLightBridge   space enumeration (NOT switching) + DisplayGeometry
  Platform/DisplayRegistry  displays, UUIDs, AX-coordinate frames
  Platform/SpaceSwitcher    switching via macOS's own Mission Control shortcuts
  Platform/SleepWakeMonitor sleep, screens-off, lock and session switching
  Platform/UpdateChecker    the only network code: is there a newer release on GitHub
  Platform/LoginItem        open at login via SMAppService.mainApp — macOS is its only record
  Platform/HotkeyManager    Carbon RegisterEventHotKey, suspend while recording
  Platform/EdgeFeedback     rate-limited beep at the ends of a directional walk
  Platform/DragMonitor      listen-only mouse tap
  Model/SpaceRegistry       which space is current, per display
  Model/WindowRegistry      live window inventory + AX observers
  Layout/Placement          the ONLY thing that mutates foreign windows
  Layout/SuspensionGate     the pause across sleep/lock/display changes: when, not what
  Layout/DragCoordinator    window and tab drags: their shared state, the target, the
                            overlay; commits through `DragHost` (the controller)
  Layout/TabController      coordinator: model -> engine -> placement -> UI
  UI/                       OverlayPanel (the base every panel shares), Furniture (every
                            per-display panel pool, the drop zones, the icon cache, and what each shows from a FurnitureScene), tab bar panels, pane dividers (both axes), drop zones,
                            empty-pane placeholders, the action palette, settings,
                            hotkey recorder, the paused/restore prompt, the header
                            buttons' tooltip, the About box
  App/                      delegate, menu bar, onboarding, DiagnosticsReport (both text dumps),
                            PaletteBuilder (every palette row, from the live model)
```

Put logic in `TabPanesCore` whenever it can be expressed without AppKit — that is what
makes it testable without a live desktop. Geometry rules, classification rules and
persistence belong there; anything touching AX or NSWindow does not.

**Panes have identity, columns had positions.** Everything — membership, focus, the
drop target, persistence — is keyed by `PaneID`, because inserting a split renumbers
every position after it. `ColumnStacks` keeps its old name and its tested invariants;
it was re-keyed, not rewritten. The only remaining positional view (`stacks`,
`windows(inColumn:)`, `paneID(at:)`) exists for migration, for log lines and for
carrying a window to another desktop, where the target's pane ids do not exist at the
source. Do not reach for it to address a pane.

**`PaneAxis` names the arrangement, not the cut.** The user's "Split horizontally"
puts a new pane *below*, which is a `.vertical` split. This catches everyone.

**The header buttons and the divider drags are the only way to shape a space.** There
is no "make N columns" action: it rebuilt the root as a flat row, so it silently
discarded nested splits. `ColumnStacks.resize(to:)` therefore **refuses** a tree with
a different leaf set — it exists for fractions edits, and the general version is one
line away with a silent loss of membership as the difference. Shape changes go through
`insertPane` / `closePane`, which move the affected windows explicitly.

Being the only way to shape a space is also why the buttons are drawn at **full
`labelColor` in 12 pt semibold, on a plate of their own**. At `secondaryLabelColor` and
11 pt medium they were the dimmest ink on the strip, which reads as *disabled* — measured
offscreen against the real drawing code, the brightest pixel of a button reached 174
where the tab label beside it reached 238; it is 229 now. Weight did more than size:
these glyphs are 1 pt strokes, so at the lighter weight most of a stroke never reached
full ink. The plate is `labelColor` at 9% (a tint, so it lifts in dark mode and darkens
in light — the same reason the inactive tab fill uses one) and covers **all the slots
including a reserved empty one**, since a plate that resized as `close` came and went
would reintroduce the reflow the reservation prevents. Hover is a
`controlAccentColor` chip with a white glyph, **clamped to the plate** and with its
radius derived from its own height — `tabBarHeight` is a user setting, and at 18 pt a
fixed inset stood proud of the plate and a fixed radius drew a circle. **This reversed a
recorded decision** that a plate behind the buttons "draws more attention than a break
needs": true of a plate doing the separator's job, false of one saying "this end of the
header is a control surface". **The hairline before the group then went too** — the plate
makes that break by itself, and a line 5 pt from its edge answered a question already
answered. Its 9 pt slot stays as padding (`buttonGroupGap`), because dropping the width
would reflow the tabs over a purely visual change.

**`refit` is always drawn, and `needsRefit` lights it instead.** Hiding it left a hole in
the *middle* of the group, which reads as a missing button rather than a kept space, and
refitting an already-fitted pane does nothing — there was no case to protect. But the
signal had to survive: a window resized larger than its pane peeks out from behind its
tab-mates, deliberately, and this button is the repair, so it draws on a **dark accent chip**
(white glyph, accent 30% towards black) while a manual size is in effect. It was an accent
glyph on the bare plate until 2026-12-13: over a real wallpaper the plate is a mid-tone as
bright as the accent, and no blue reads against that. Hover is the same chip in plain accent.

**`close` is now drawn disabled on the only pane, not hidden** (2026-07-29) — so all four
slots always hold a button and the reservation only has to keep the *footprint* fixed.
Hiding it was defended on the grounds that closing the only pane is forbidden by the model
rather than a harmless no-op, which is true and turned out to be the wrong thing to draw:
a gap at the end of a plate of three glyphs reads as a button that failed to render, not as
one that does not apply. The disabled state also has somewhere to put the *reason*, which
an absence does not — `HeaderButtonKind.disabledReason`, in the tooltip, reusing the
enabled label's words: *The only pane — there is no neighbour for its tabs*. Three
consequences: no hover chip (an accent chip is a promise the press works, the same rule as
the palette's digit badges), the click is **swallowed** rather than falling through to the
header (falling through selects the pane and raises a window, and answering a press on a
dead control by raising something is worse than answering it with nothing), and the
middle- and right-click guards over the slots stopped testing visibility at all — a dim
button is still a button, so neither the palette nor a tab close may fire from one.

Dim is the **draw fraction, not a third tinted image** (0.35, `disabledGlyphFraction`), and
that is compositing rather than convenience: `tintedSymbol` fills `sourceAtop` over an
already-black template, so a translucent tint blends towards black — which dims a white
glyph in dark mode and does *nothing* in light mode, where `labelColor` is already black.
Dropping the fraction lets the plate and wallpaper through, which is the same in both.
Measured offscreen, strongest glyph pixel: dark over #202020, enabled 216 / disabled 123;
light over #E8E8E8, enabled 1 / disabled 139 against a background of 232. The fraction is a
small lever — antialiasing compresses it, and 0.25 only reached 109 in dark mode.

Slots are **22 pt with a 3 pt glyph inset**: the glyph stays 16 and the gap between two
of them is 6 rather than 4. The inset is its own constant precisely so those two can move
independently — widening the slot alone grows the glyph and leaves the gap where it was.

**The header buttons' tooltips are our own panel, not `addToolTip`.** They were registered
with AppKit's from the day they landed and never appeared — same cause as the cursor
problem below: an `LSUIElement` agent showing a `.nonactivatingPanel` is never the *active*
app, and tooltip display is arbitrated for the active app. `UI/HeaderTooltipPanel.swift` is
one shared panel we place ourselves: `ignoresMouseEvents` (it lands where the hand is
already going), below the button and flipping above only where there is no room, 0.5 s,
`PanelLevel.headerTooltip` = `.floating + 2` so it is never under the bar it describes.
Everything cancels it — leaving, moving to another button, any press, and `hidePanel`,
which is the one that matters: switching to a native space hides the headers with the
pointer still, and would otherwise leave a label over a bare desktop. `apply` cancels and
drops hover too, since `hoveredButton` indexes the array it just rebuilt. **The tabs keep
AppKit's**, deliberately: a truncated title also lives in `--inspect` and the palette, so
one unexplained mechanism is enough.

If you change any of this, **render it and look** — an offscreen probe compiling the real
`TabBarContentView` is how every number here was got, since `screencapture` needs Screen
Recording that a terminal does not have. The tooltip panel can be driven the same way:
`schedule`, run the runloop past its delay, then read the frame it chose.

Building such a probe, since this is fiddly enough to have cost time twice:

```bash
swiftc -o /tmp/probe Sources/TabPanes/UI/{TabBarPanel,HeaderTooltipPanel,PanelLevel,OverlayPanel}.swift \
  stubs.swift main.swift -I .build/out/Products/Debug .build/out/Products/Debug/TabPanesCore.o
```

There is **no `libTabPanesCore` to link against**, so `-lTabPanesCore` fails; the build leaves the core
as one prelinked `TabPanesCore.o` beside its `.swiftmodule`, and that is what you pass. (Older
toolchains wrote `.build/debug/Modules` and per-file objects under `TabPanesCore.build` — if
those paths exist, they work the same way.) `stubs.swift`
supplies `DisplayGeometry` so the platform layer does not have to come along (the `CGRect`
helpers live in `TabPanesCore/Geometry` and arrive with the object files); only `TabBarPanel` (the `NSPanel`) uses them, never the view being
measured. Then fill a `NSBitmapImageRep` with a wallpaper colour and call `view.draw` into
it directly — `cacheDisplay(in:to:)` wipes the fill first, so every measurement comes back
against transparent black and the light-mode case reads as nonsense. Set
`NSAppearance.current` per case: **measure both**, because compositing bugs here are
routinely visible in one appearance and invisible in the other, which is exactly how
`disabledGlyphFraction` earned its shape.

## Keyboard shortcuts

Seven actions, all remappable in Settings › Keyboard, all clearable. One ladder on
the arrow keys, a modifier per rung, plus the palette on the top rung's `T`:

| | |
|---|---|
| `⌃←/→` | previous / next desktop |
| `⌃⌥←/→` | focus one tab along |
| `⌃⌥⇧←/→` | carry the window one tab along |
| `⌃⌥⇧⌘T` | the action palette — every destination that has a name |

**The palette has a second trigger: right-clicking a tab**, which opens it for **that
tab's window** rather than the focused one, and describes **that header's display** rather
than the menu bar's. It deliberately does **not** activate or raise the tab — acting on a
tab without switching to it is the whole point — and only a *tab* opens it: the bare part
of a header and a header button both do nothing, matching middle-click, which also only
arms on a tab. Same tab again closes it, a different tab re-shows it there. Two
consequences worth knowing: `moveFocusedWindow(toDesktop:carrying:on:)` takes the display
as a parameter for this (it resolved `activeDisplay` and used it four times, so a
right-click on the second display counted the first one's desktops), and
`AppDelegate.showPalette(display:key:subject:trigger:)` is one entry for both triggers, and
`PaletteBuilder` the one builder,
so no row builder needed to learn which one it was. It is deliberately **not** an
`NSMenu` — the palette *is* the menu, and two implementations of the same destinations is
the thing to avoid.

**The palette replaced `moveWindowToSpaceLeft/Right`, which are gone.** A relative
move clamped at the ends and stepped one desktop per ~0.85 s gesture, on a
four-modifier chord that said nothing about where the window would land.
`UI/ActionPalettePanel.swift` names every desktop, every pane, and the status menu's
own actions instead.

**Three regions: a rail, its list, and a control strip** (496 pt wide, revised 2026-07-28).
The whole shape falls out of one rule: **the rail holds only what has a list.** A
master/detail layout assumes every rail entry has a detail, and four of ours have none —
Layout is a two-state control, and Close tab, Settings and Quit simply happen — so
`PaletteContent` splits `groups` (each of which *must* have children) from `footer`. An
empty detail pane is then impossible by construction rather than something to design. It
also gives Layout the right home: as a row among rows it was the only one that neither
highlighted nor opened anything, which reads as broken; in a strip of controls it is
unremarkable.

**The child submenu panel is gone**, and with it most of what it cost: the two panels had to
overlap by a few points so the pointer never crossed bare desktop, leaving a row could not
close the submenu (only entering a *sibling* could, or the diagonal move heading in would
close it), the submenu deliberately could not become key so the palette dispatched its
keystrokes, and two frames had to be flipped and clamped at a screen edge instead of one.
Folding the list into the panel deletes all of that instead of tuning it — and the
destinations are no longer hidden behind a blind first step.

Details that are decisions: the header is **icon-led and one line**, truncated in the
**middle** — a terminal's title is a path and *both* ends identify it, so the middle is what
gives way; the subtitle carries the space *and* the subject's `pane N, tab M of K`. The
rail's label and its list heading are **different strings** (`listTitle`), because the rail
is 162 pt and `Send window to desktop` does not fit — which also let the two desktop entries
stop sharing wording (**Send window to** against **Switch desktop**). Hovering a rail entry
**swaps the list**, safe now that there is no gap between the two for the pointer to fall
through. The rail entry owning the visible list stays marked **softly** (accent 20%) while
the keyboard is in the list, because two full-accent rows would claim two things are about to
happen. `⇥` cycles rail → list → strip and is the only way to reach the strip; digits belong
to the **list** from any region, since only one list is ever on screen. The hint is rebuilt
per region and stays **derived from the rows drawn**, never asserted — `1…9 choose` was a lie
on a display with five desktops.

**The strip is drawn first, above the rail, and the panel never resizes.** Both are about
the hand rather than the eye: the list's length depends on which group is open, so anything
below it moves as the pointer merely *crosses* the rail — and a target that shifts while you
reach for it is the worst thing a menu can do. So the fixed things go above the varying one,
and `split()` reserves the height of the **longest** list (`reservedListHeight`) so the frame
itself stops moving too. `resizeToContent` is gone; it grew the panel downward from its top
edge, which kept the header still and moved everything else. The cost is empty space under a
short list, which is the right way round.

**The strip is one line, which cost it a label.** All four items with full labels want
~492 pt of a 450 pt strip, and an over-full `NSStackView` does not wrap — it draws the
segmented control straight over the word "Layout". Measured, not guessed. `Tabbed | Native`
names itself, so the word went and the glyph stayed; everything that is *pressed* keeps its
label, because an icon whose only name is a tooltip is the bet that already failed for the
pane-header buttons.

Two more shape decisions: it **opens at the pointer**, not centred — flipping side rather
than sliding at a screen edge, then clamping — so *where it is drawn* and *what it acts on*
are deliberately different questions, and the subtitle naming its display is what keeps
that honest. And the mode is a **button strip** (`PaletteRow.segments`) rather than two
rows and a checkmark, which is one row shorter and puts the current state where it is read
instead of hunted for. **The row around a strip is inert** (`PaletteRowView.isSelectable`):
it was an ordinary row first, and hovering it lit the full width in accent, which claims
the row is what you press when only the two segments are — no hover fill, skipped by the
arrows, and a click beside the segments does nothing. `hitTest` makes its one exception for
the control, since a strip must take its own clicks; layout is therefore mouse-only from
the palette, which is the right trade for two buttons whose state is visible. The **Window
Inspector is deliberately not in the
palette** — debugging window, one click away in the status menu, and the palette is worth
more short than complete. A **disabled row gets no digit badge**, since a badge is a promise
the key works. **`Close tab` appears on the right-click path only**, and that is the one row
here whose presence is *not* data-driven. It was data-driven first — offered whenever the
subject happened to be a tab — and that is the wrong test: what matters is not whether the
window is a tab but whether the user **pointed at one**. Right-clicking a tab makes "close
tab" mean the thing under the pointer; the same row on a chord means "close whatever I last
focused", which is a destructive action aimed by inference. `PaletteTrigger` carries it. The
data-driven test still applies on top (`paneLocation(of:)` resolving *and* that space having
a layout — membership outlives native mode, so the location alone would offer to close a tab
on a desktop showing none). It also forced
`closeTabOnMiddleClick` out of `TabController.closeTab` and into the `panel.onCloseTab`
closure in `makeTabPanel`: it is a preference about the *middle-click gesture*, and gating
the shared method on it would have made the palette row silently dead. Still read live
there on every press, which is what the check was in `closeTab` for. The panel
**activates the app** (`NSApp.activate`, handed back on hide),
alone among our panels: an inactive app receives no key events at all, so the keyboard
would otherwise be dead. Safe because `WindowRegistry.appActivated` ignores our own pid,
and because the subject window is resolved *before* the panel appears and passed to
`moveFocusedWindow(toDesktop:carrying:on:)` rather than re-resolved from AX focus after our
own panel has been frontmost.

`TabController.moveFocusedWindow(toDesktop:carrying:on:)` is absolute —
it refuses an out-of-range index and the desktop already showing rather than clamping,
because a "move" to where the window is holds it for the full `switchTimeout` waiting
for a transition that never comes. Retiring the two cases needed **no schema bump**:
`Lossy` in `ConfigStore` drops an unrecognised binding, and the unconditional pass at
the end of `migrate` gives the new action its default in every existing config.

**A desktop is listable only if it has its own "Switch to Desktop N" shortcut, and both
lists use that one rule** (`DesktopListing` in `TabPanesCore`, tested, applied once by
`PaletteBuilder.desktopList`). That keystroke *is* the whole mechanism at
both ends: the palette posts it to switch, and `WindowSpaceMover` posts it while holding a
window to send one.

**The unreachable ones collapse into a single disabled row** naming them —
`Desktops 6–8 · no shortcut` — and it is absent entirely when every desktop has a shortcut.
Eight desktops with five shortcuts drew three consecutive dead rows repeating one reason and
setting the panel's height for nothing. It names the indices rather than saying "3 more",
because those are the numbers the user has to go and bind. Not necessarily a contiguous tail
either — shortcuts are the user's to bind, so 1, 2, 4, 5 leaves a hole at 3 and the summary
lists them. The *current* desktop is always listed even without a shortcut, because "you are
here" is information rather than a destination.

**This retired per-row reachability, which had been got right twice before.**
`switcher.isAvailable` was a global "any shortcut at all", and testing it reported desktop 6
as live on a machine with ⌃1…⌃5 bound; the fix was to judge per row, and since
`SpaceSwitcher.perform` can *step* with "Move left/right a space", a shortcut-less desktop
stayed **live** in the switch list — disabling it would have taken away something that
works. All true, and given up on purpose: the two lists then disagreed about whether desktop
6 existed, which is the first thing a user notices and reads as one of them being broken.
And a walk to desktop 8 from desktop 2 is six animated transitions, about 2.7 s, which is not
what a named destination in a menu should mean. Stepping is still there on `⌃←/→`, one press
per desktop; `SpaceSwitcher.perform` is unchanged and still steps when asked.

`⌃←/→` is macOS's own factory chord, taken deliberately. Where the user still has
"Move left/right a space" enabled on it, `AppDelegate.bindingsToRegister` **does not
register ours** — the action's job is to post that same chord, so owning it would
re-trigger us. macOS still switches, the model still follows the space-change
notification, and Settings says "handled by macOS itself" rather than looking live.

Changing a *default* needs a schema bump: the old chords are already written into
every existing config, so `ConfigStore.migrate` rewrites a binding only when it
still matches that action's `supersededDefaults` entry **and** has no `keyLabel`
(only recording sets one, so nil is "never chosen by hand"). Mapped in one pass from
a snapshot — two of the new chords are other actions' old ones, and applying them in
sequence cascades.

Focus and move walk **one flat order over every tab of every pane**
(`ColumnStacks.allWindows`) on the display owning the menu bar, crossing pane
boundaries. That order is the in-order walk of the tree's leaves — left to right, then
top to bottom — so a column split into rows is visited top row then bottom row before
the next column starts, and recursion cost the documented meaning nothing.
`adjacentWindow(to:forward:)` and `shift(_:forward:)` in `TabPanesCore` are the whole
traversal, so it is unit-tested without a desktop. One asymmetry: `shift` steps into
an **empty** pane, `adjacentWindow` skips it — dropping a window into an empty pane is
how the user fills it, but focus has nothing to visit there.

**Every tab is drawn or behind the overflow button** (2026-12-13): `TabStrip` (`TabPanesCore`)
*counts* how many fit and derives the width from that. Never clip the row by testing a tab's
far edge — the width fills the row exactly, so rounding alone drops the last one, and that
is how the newest window went without a tab at 13 tabs on a 1728 pt display. The strip
slides only as far as the active tab needs, so **tabs can be hidden at either end**, each
with its own button (`«4`, `»3`) listing only its own side — one button for both was tried
and read as pointing the wrong way. Anything turning a drawn index into a slot must add the first drawn one. Each tab's close
button (`showTabCloseButtons`) runs the same `closeTab` as middle-click, commits on mouse-up,
and does not select the tab.

**The first header button lists the apps with an untabbed window on this desktop**
(2026-12-13), because a window with no tab leaves no trace once a pane covers it. One row
per *app*; choosing it raises all its untabbed windows there, back to front, since
activating an app brings only its main window. Why a window has no tab does not matter —
Always Float, a dialog, fixed-size, dragged out — only that it is a real one
(`WindowClassifier.isListedAsFloating`) **and in no pane**, which the caller checks: a
blocked project window reads as a dialog and still has its tab. It draws on the same
dark accent chip as a pending `refit`, with a count of the apps, in a slot that is always wide enough for one. Disabled, not hidden, when
there is nothing to list.

**A floating tab is a pane member we never frame** (2026-12-24, `tabFloatingWindows`, off by
default): the windows that button lists get a tab too, and the button still lists them. The
setting is read in one place, `WindowClassifier.getsFloatingTab` via `isTabEligible`; with it
off the model holds none, so no reader filters. "In a pane" therefore no longer means "framed":
code asking about the **screen** — furniture anchors, `reconcileZOrder`, window drags, re-homing,
the dialog check behind the hold — must exclude `TabController.floatingTabs`. **A window
`reconcile` drops returns to its old pane if it comes back** (`ColumnStacks.departed`), which is
what survives toggling the setting, and applies to a window restored from the Dock too. Not
pruned against the registry: that is on-screen only, so a minimized window looks closed.
Verified on the live desktop 2026-12-24 (spec items 108–109).

**Tabs can also be dragged** (2026-12-05): along their own header to reorder, onto another
pane's header to land between two of its tabs, or onto a pane *body* to join the end — any
pane, any band, any display. The view that took the press keeps receiving the drag even
after the pointer leaves its panel, so `TabBarContentView` only **reports** the pointer and
`DragCoordinator.tabDropTarget(at:)` asks every visible tab bar on that display for a slot
before falling back to `LayoutEngine.paneID(at:in:)`. A slot is a **gap as drawn**
(`ColumnStacks.assign(_:to:slot:)`): in a reorder the dragged tab is still drawn, so both
gaps beside it mean "where it is" and the dragged tab stays put, faded, rather than reflowing
the row under the pointer. Three deliberate differences from a window drag: letting go off
the layout is a **cancel, not a detach** (a tab is not the window); a reorder within a pane
keeps a hand-set size, because only a *different* pane asks for a new frame; and over a
header the pane overlay is hidden, because the insertion bar is the answer and a lit pane
would say "anywhere in here". The press still selects the tab, as a browser's does.
**A tab drag does not move the window**, which matters once the drag crosses a desktop
switch: the window is still on the desktop it started on. `TabController.dropTab` therefore
assigns directly only when the window is on screen; otherwise it switches back to the
window's desktop, waits out the space quiet period, carries the window with
`WindowSpaceMover` and only then assigns it to the slot. Assigning it regardless put it in a
pane of a desktop it was not on, claimed there and unmanaged where it was. A window on
another *display's* desktop is refused — the gesture switches one display's desktops.
`SpaceSwitcher.switchAndWait` is the awaitable switch this needed.
A **copy of the tab follows the pointer** (`UI/TabDragGhostPanel`, one shared click-through
panel at `PanelLevel.tabDragGhost`, above the drop zones it rides over), drawn by the same
`drawTab` as the header so it cannot drift from the real thing, and held at the point it was
grabbed. It decides nothing — the drop comes from the pointer, as always. If the source
header is hidden mid-drag its mouse-up never arrives, so `hidePanel` cancels the drag
through `DragCoordinator.tabDragCancelled`: the ghost *and* `isDragging`, which left set
would keep the placeholders hidden and the drag-out path muted.

**Off the end of a display, both walks carry on to the next one** (2026-12-06), in the
arrangement System Settings › Displays records: `DisplayNeighbours` (`TabPanesCore`) picks the
nearest display whose centre is further that way — diagonal included, straight above or
below not. Move enters it at the near end of its flat order (right → first pane's front,
left → last pane's back, `ColumnStacks.entryPane`) through `assign`, the cross-display
drop's path, so the claim comes with it; focus enters at its first/last window. A native
or fullscreen neighbour **stops** the walk — it is not skipped, and no window is carried
onto a desktop we do not manage. Verified on the live desktop 2026-12-06 (spec item 101),
including that the next press continues on the new display — the menu bar follows the raise.

Nothing wraps. Both outermost ends, and both ends of the desktop list, stop and beep through
`EdgeFeedback` (rate-limited: Carbon hotkeys auto-repeat when held). A silent no-op
reads as a dropped keystroke. `SpaceSwitcher.switchRelative` must detect the
out-of-range step *before* clamping, or `perform` returns early in silence.

**"Is this space ours" has one answer: `SpaceStatus`** (`TabPanesCore`), asked through
`TabController.status(on:key:)`. Fullscreen outranks the mode. `managedLayout(on:)` adds
"and `refresh` has laid it out", which is what furniture and drops need; `managed(_:)` is
the keyed form, which follows `layouts[key]` alone. Do not write `mode == .tabbed` to mean
"managed" — the status menu reads the mode only to *display the setting*, which stays
`tabbed` while a fullscreen app is in front.

Focus and move are **silent** on a native or fullscreen space — the action does not
apply there, and a beep per press would be noise. `TabController.managedStacks`
tests `layouts[key]`, not `model[key]`: membership outlives a switch to native
mode, and `refresh` is what clears the layout for spaces it leaves alone.

**`SpaceModel` (`TabPanesCore`) owns membership, focus and claims**, and its dictionaries are
`private(set)`: every change goes through a tested method that carries the rule — `assign`
takes a window out of every other space and claims it, `detach` drops the claim, `update`
drops a focus naming a pane the edit removed. Do not re-state those rules at a call site;
add a method. Layouts stay outside it — they are geometry derived from it each refresh.

**The tree in `model[key]` is the authority for a space's shape**, and
`settings.layout` is only where it is saved. There is deliberately no sync back from
the config into the model — two copies of the shape is what folding `columnCount` and
`fractions` into `layout` removed. `settings.paneTree()` generates fresh pane ids when
nothing is saved, so call it **once** per space and keep the result.

A cleared shortcut is `keyCode == nil`, which is deliberately different from the
binding being absent — see the persistence trap below.

## License and network

TabPanes is **GPL-3.0** (`LICENSE`, copied into the bundle by `build-app.sh`) and makes
**one network request**: `UpdateChecker` asks GitHub for the latest full release, at launch,
daily and when the setting is turned on, and only reports it. The README's Privacy section says exactly what is sent and
that turning the setting off means no connection at all, so anything that would send or
store a new kind of data changes that section in the same commit. Leave the explicit
`User-Agent` and `Accept-Language`: the defaults name the app and macOS versions and the
user's languages. `resettingPreferences` keeps the setting, so a reset cannot undo an
opt-out. A release marked *pre-release* on GitHub notifies nobody. There is no license state and no gate before managing starts.

**An agent has no Edit menu, so ⌘V does nothing in a plain `NSTextField`.** The editing
shortcuts arrive through the Edit menu and `NSApp.mainMenu` is nil here; any text field
that takes pasted input has to handle them itself.

## Traps that have already bitten

Each of these cost real debugging time. Do not re-derive them.

**Coordinate systems.** AX/CoreGraphics use a top-left origin with y down, from the
*primary* display; AppKit uses bottom-left with y up. All conversion goes through
`DisplayGeometry` — never hand-roll a flip, and never flip against "the tallest
screen edge" (wrong on multi-display; the constant is the primary display's height).
`CGEvent.location` is already AX coordinates; `NSEvent.mouseLocation` is not.

**The window inventory is per-space.** `CGWindowListCopyWindowInfo(.optionOnScreenOnly)`
lists only the current space's windows. So: only ever reconcile the *active* space's
pane membership — windows on other spaces are absent, not closed. And re-read the
inventory on every space change; a cached one describes the space you just left.

**Raising activates an app, and activating an app can move the user between spaces.**
This produced an endless bounce out of tabbed spaces. Rules: never raise a window
that is not in the current on-screen list; raising is suppressed for a 0.4 s quiet
period after any space change (`lastSpaceChange`), on every code path including AX
notifications; focus reconciliation runs only after a switch is *verified* and only
when nothing on the target space already holds focus.

**Apps do not honour frames the way you expect.** Verified behaviours:
- *IntelliJ* takes the exact rect — usually. On 2026-12-05 two project windows refused
  a 903×502 pane outright and stayed 903×1040 through every strategy (cause not yet
  measured; `StackSpike probe` is the next step). A window larger than its pane cannot
  be centred either — macOS clamps the top edge to the menu bar — which is why
  **centring is the terminal rung**: it leaves the stubborn set whatever lands, or the
  verification loop re-centres and logs it every 0.35 s.
- *Terminal* quantises to whole character cells and will never report the exact
  rect — hence `settledFrames`, which remembers where an app landed for a target so
  it is not resized on every refresh.
- *Firefox* applies a resize and a move correctly on their own but **loses one when
  both arrive together**, computing the new origin from the size it was asked for
  while keeping the size it has. Hence `FrameStrategy.staged`: one attribute per
  verification pass, using the 0.35 s pass timer as the delay, since the main thread
  cannot block.
- An immediate read-back after an AX write cannot be trusted. Verify on a later pass.

`Placement` climbs a strategy ladder and **learns the winner per bundle id**, so new
quirky apps are handled without hard-coding. Diagnostics lists what was learned.

**Some apps expose internal panes as separate AX windows.** cmux reports each pane
as an `AXDialog` at a real size. The classifier floats them correctly, but focusing
one must resolve to the app's *pane* window (`paneWindow(for:in:)`) or the tab
bar loses its selection and keyboard actions target an app's internal pane.

**And some apps report a dialog as `AXStandardWindow`.** IntelliJ's *Run/Debug
Configurations* does, and on one occasion its project window reported `AXDialog` while that
dialog was up. The subrole is therefore not the last word: `WindowClassifier` also floats a
"standard" window whose title bar is a dialog's — **no fullscreen button and no enabled
minimize**, both conditions. Measured through the Inspector's `ax:` line, which exists for
exactly this question: every document window had a fullscreen button, the blocked project
window kept its disabled one, and utility windows (System Settings, our Inspector) lack one
but minimize. The two buttons are read in `makeSnapshot` only for windows claiming to be
standard. **And the blocked window's attributes are the dialog's to change.** With the dialog up, the
project window's tab vanished from its header (2026-12-05) — it had read as untabbable and
the next refresh evicted it, silently. **Confirmed by the hold's own log line the same day:
IntelliJ's project window reports subrole `AXDialog` for as long as one of its dialogs is up**,
and `AXStandardWindow` again once it closes — every time, not once. So a
window **already in a pane** keeps its tab through the reasons a modal can flip — subrole,
dialog title bar, not resizable (`WindowClassifier.keepsMembership`, applied in
`TabController.isTabEligible`) — and is still removed for real ones: minimized, fullscreen,
another layer, excluded, ours, degenerate. A window never tabbed gets no hold, so a dialog
or a cmux pane floats on first sight as before. **The hold lasts only while the app shows
another on-screen window in no pane** (the dialog, or a sheet — read from the window
server, since a sheet is not among the app's AX windows); unconditioned, a window that
turned fixed-size for good kept its tab forever. A held window is **not framed**
(`Placement.heldThroughFlip`), since a frame refused because of someone else's dialog
would teach the whole app a strategy, and the wake re-home filters through the same
`isTabEligible`, or a blocked member skipped re-homing and `reconcile` scrambled it. **And
ending a hold re-reads the window from AX first**: the window server drops a closed dialog
before the owner's cached snapshot is refreshed, so the snapshot still said `AXDialog` with
no dialog left and the member was floated out of its pane for one refresh. The hold logs `keeps its tab though it now
reads as …` on the way in, which names whichever attribute actually flipped.

**Some spaces report an empty `uuid`** (observed on macOS 26). `SkyLightBridge`
falls back to `space-id-<ManagedSpaceID>`; without it two such spaces collide on one
config key and overwrite each other's layout. Some AX elements report window id 0 —
not addressable, always skipped.

**Tab order is not z-order.** `ColumnStacks` keeps a *stable* display order plus an
explicit *active* window per pane. Conflating them makes tabs reshuffle on every
click and makes cycling toggle between two windows instead of visiting all of them.

**Tab bar state must be read from the live model, not the cached `LayoutResult`.**
Activating a tab changes no geometry, so no layout is recomputed and the cached
copy's `activeWindow` is stale immediately.

**The gap has a floor on BOTH axes, and the divider lives in it.** A split with more
than one child gets `max(metrics.columnGap, LayoutEngine.minimumDividerGap)` (6 pt).
The divider's grab band fills the gap exactly, which is the whole point: it can
then never sit over a window edge, scrollbar or resize corner — as true for a row
boundary as for a column one. That holds at *any* non-zero gap, so the floor is an
ergonomics number, not a correctness one: it was 12, which meant the default
`columnGap` of 8 never took effect. Since 2026-12-06 it is also the default gap and the
bottom of the Settings range — a smaller value changed nothing on screen — and the tab
bars' `minimumPaneBreak`, so header edges line up with the windows under them. Anything drawn in the band — corner radius, grip
pill — must be derived from the band's own width for the same reason. The stored
setting is never rewritten, only the effective one. `ColumnDividerPanel` is **one panel per divider, not one per display**
— a panel covering the usable area would sit above every window at `.statusBar`, and
clicks on its transparent region are not dependably passed through. It grows to the
usable area only for the duration of a drag. A drag previews with a ghost line and
**commits once, on mouse-up** — Firefox needs several 0.35 s staged passes per frame
and cannot track a pointer. Panel levels live in `UI/PanelLevel.swift`: tab bars and
dividers are at `.normal`, ordered among the windows (below) — desktop furniture, not
system chrome — and the drop-zone overlay is above everything at `.statusBar`. The **empty-pane placeholders are deliberately
the exception**, at `.normal − 1`: they are the only furniture naming a pane that holds
no managed windows, so nothing of ours is lost behind, and a floating dialog or a
window mid-drag crossing the area draws over them instead of wearing an accent tint.
The **action palette is the one panel above the drop zones** (`.statusBar + 1`): it is
not furniture, it is up only while the user is choosing from it, and a window covering
something summoned by keystroke would make the keystroke look dead. Still below the
restore prompt (`.statusBar + 2`), so the way out of a paused state outranks it.
The **onboarding window is a step above the furniture** (`.floating + 1`), not level
with it: it carries the one instruction the app cannot work without, and a tie at
`.floating` would be decided by whichever was ordered front last — and the furniture is
re-ordered every pass. Invisible during the actual first
run, where there is no permission and therefore no furniture; it bites the other way in,
because onboarding is also reachable from the status menu long after the app is managing
windows. It stays below the drop zones, the palette and the restore prompt, which are all
momentary and asked for.
**Headers and dividers are ordinary windows in the stacking order** (2026-12-05). Each panel
is at `.normal` and ordered **directly above its anchor** — the frontmost tabbed window over
its own pane(s), `FurnitureOrder.anchor` in `TabPanesCore` — on every pass (`OverlayPanel.restack`).
A dialog in front of a pane therefore draws over its furniture like any window, and the
tabbed windows beside the furniture stay underneath it. Three things were tried first, in
one afternoon, and each is a trap:

- **`.floating`** (the original): above every ordinary window, so it drew across a floating
  IntelliJ dialog.
- **`.normal − 1`**: the divider stopped working. Every window has an invisible resize
  border a few points *outside* its frame; in a 6–8 pt gap the neighbours' borders cover
  all of it, and the press resized a window. Furniture must be above its neighbours.
- **Hiding furniture a dialog covered**: worked, after learning that geometry alone is not
  enough (System Settings sat *behind* every pane across the gap and hid the divider for
  good — "in front" has to come from the window order). Rejected by the user: drawn under
  the dialog, not gone.

Ordering a panel relative to **another app's** window is honoured by the window server —
measured with a probe, which landed between IntelliJ's project window and its dialog. The
order has to be re-asserted, because activating an app brings all its windows forward over
ours: every focus change schedules a furniture pass (50 ms, coalesced), as does any move of
an untabbed window. A divider **drag** lifts that panel to `.floating` for its length, since
it grows to the tiled area to draw its preview. Our panels being normal-level windows means
every "which window is in front / under the pointer / did one appear" question excludes our
own pid — `WindowRegistry.userWindows()`, and `SpaceSwitcher.reconcileFocus`, which would
otherwise activate our agent for a header in front.
Sharing a level is safe because the two accept
clicks in disjoint areas: a divider panel *is* its own gap, and
`TabBarContentView.hitTest` declines everything outside a header, so the break
between two headers falls through to the divider whatever the z-order. The drop zone
being on top is why `DropZoneOverlay` trims `tabBarHeight` off each zone rect.

**`TabBarPanel` is one panel per *band* of headers, for the same reason.** It was one
per display until rows existed; with rows the union of every header spans from the top
row's strip to the bottom row's — most of the display — and that panel would sit over
every window relying on click-through, the exact bet the divider panel refuses.
`Furniture.showTabBars` groups the pane models by `tabBarRect.minY` and pools one panel per
distinct height. There is a second reason: `isCoveredByOurPanels` reads panel
*frames*, so one tall panel would report most of the display as obstructed and leave
`WindowSpaceMover` nowhere to grab.

**A divider carries its own node's box and fractions.** `LayoutResult.Divider` has
`axis`, `path`, `nodeRect`, `fractions` and the two sibling rects, so a commit needs
nothing but the divider — a nested drag must divide *its parent's* box, not the
display's usable area, and re-deriving the tiling arithmetic at the call site is how
those two drift apart. The AX↔AppKit conversion is the real hazard on the vertical
axis: x is the same in both systems, y both shifts and **inverts**, so the allowed
range has to be re-ordered after conversion rather than mapped end for end.

**Panels must be `.transient`, never `.stationary`** — set once, in `UI/OverlayPanel`, the
base of every panel we draw; a new panel subclasses it rather than copying the flags. AppKit's own words:
`.stationary` is "unaffected by exposé, stays visible and stationary, like desktop
window" — an explicit opt-out — while `.transient` is "floats in spaces, hidden by
exposé". With `.stationary`, the tab bars were drawn across Mission Control's
desktop-preview strip. `.canJoinAllSpaces` is in a different group (which spaces a
window joins, not how it participates in Exposé) and still works with `.transient`,
which is what lets one panel per display serve every space.

**Lowering the window level does *not* keep a panel out of Mission Control.** That
was tried first and changed nothing: the collection behaviour decides Exposé
participation, the level does not. For anything about Spaces, Exposé or fullscreen,
read AppKit's description of the exact `collectionBehavior` flag first — it is
unusually explicit.

**We are never the active application, so `cursorUpdate` is not enough.** An
`LSUIElement` agent showing a `.nonactivatingPanel` never becomes active, and
cursor management is arbitrated for the *active* app — so `cursorUpdate` and
`addCursorRect` fire unreliably, and the frontmost app re-asserts its own cursor as
the pointer moves. `ColumnDividerView` therefore calls `NSCursor.set()` on every
tracked `mouseMoved` (and on `mouseDragged`, where the pointer has left the band
entirely), and hands the cursor back with `NSCursor.arrow.set()` on exit. The same
applies to hover paint: at 12 pt over arbitrary wallpaper, a grey wash subtle enough
not to look like a bug is invisible, so the lit state uses `controlAccentColor`.

**App activation had no observer at all.** Until this was found, `WindowRegistry`
watched only launch and terminate, so Cmd-Tab reached the model through nothing and
the tab bar kept highlighting the window the user had left. Fixed with
`NSWorkspace.didActivateApplicationNotification` (read the app's
`kAXFocusedWindowAttribute`, fall back to `kAXMainWindowAttribute`, route through
the existing `onFocusChanged`) plus `kAXMainWindowChangedNotification`, which some
toolkits send instead of the focused variant when cycling with Cmd-`. That path is
inside the space quiet period like every other raise-capable path, and
`handleFocusChanged` resolves its space from the *window*, not from `activeKey`, or
activation on a second display is silently dropped.

**But the quiet period then swallows Cmd-Tab across spaces.** Cmd-Tab to an app on
another space switches the space *and* activates the app in one gesture, so the
activation notification lands inside the quiet period and is dropped — right space,
right focus, stale tab. `adoptFocusAfterSpaceChange` re-reads focus in the settle
timer and feeds it to `applyFocus`, which is `handleFocusChanged` minus the guard.
Safe, because recording an active tab raises and moves nothing. It must run
**before** the settling `refresh`, or `reconcileZOrder` raises the stale active
window back over the one the user just switched to.

**Space switching goes through macOS's own shortcut, never `CGSManagedDisplaySetCurrentSpace`.**
That call was the original primary strategy and has been removed: it writes the CGS
current-space field without moving the window server, so the display keeps showing
the old space while every CGS reader thinks it moved — and macOS's own switching
then refuses to act, because it also thinks it is already there. The user is stuck
until they open Mission Control. Measured 5 ways, including the
`CGSShowSpaces`/`CGSHideSpaces` pairing. `CGSCopyManagedDisplaySpaces`
(enumeration) is fine and still used; the setter is no longer resolved at all.

**Never verify a private-API write by reading the state that write sets.** This is
why the above went unnoticed for so long: `verify` compared the CGS current-space
UUID with the value it had just written there, so it always passed. The app logged
`switched to space 2 in 215ms`, marked itself healthy, and never tried the path
that works. Verify against independent ground truth — here the per-space on-screen
window list.

**Symbolic hotkey chords are user-configurable, so read them, never assume them.**
`postRelativeKeystroke` hard-coded `⌃←`/`⌃→` for "Move left/right a space"; on the
machine this was diagnosed on those had been remapped to `⌃⇧←`/`⌃⇧→`, so the
posted chord was *disabled* and did nothing, silently. Chords now come from
`com.apple.symbolichotkeys` and Diagnostics prints each one. **And an enabled entry
need not store a chord**: ticking the box without changing the keys writes only
`enabled = 1`, meaning the factory chord. Reading that as disabled made a machine with
working `⌃←/→` report "NO shortcut enabled at all", refuse to step from the status menu,
and register our `⌃←/→` over macOS's own. `SymbolicHotkeys.factoryChords` supplies the
defaults known for certain and nothing else.

**Switch to Desktop *N* is symbolic hotkey `117 + N`, and it does not stop at 4.**
"Only desktops 1–4 have ids" was an assumption written up as a platform fact; id 122
is Switch to Desktop 5. Ids the user never bound are absent from preferences, which
reads as unavailable and starts working the moment they enable it. A desktop with no
number is still reachable by *stepping* with `Move left/right a space`, one keystroke
per desktop of distance, spaced 0.45 s so the animated transitions do not swallow
each other. Only when neither mechanism is enabled is a desktop truly unreachable —
which beeps, and is named in the log and the status menu.

**No private API can move a foreign window between desktops. Measured, all of
them.** `CGSMoveWindowsToManagedSpace`, its `SLSMoveWindowsToManagedSpace` twin,
`CGSAddWindowsToSpaces` + `CGSRemoveWindowsFromSpaces`, and
`CGSSpaceAddWindowsAndRemoveFromSpaces` every one resolves, returns
`kCGErrorSuccess`, and moves nothing (macOS 26, SIP on, foreign window, 2.5 s of
polling, ground truth = the per-space on-screen list). `CGSGetWindowTags` reads back
zeroes, so make-it-sticky-then-switch is shut too. Success returns from calls that do
nothing is the `CGSManagedDisplaySetCurrentSpace` trap again — **do not spend another
afternoon on this ladder.** `WindowSpaceMover` therefore performs the gesture macOS
itself supports: hold the window, post "Switch to Desktop N", release. **Verified
working on the live desktop**, ~0.85 s end to end, of which ~340 ms is macOS's own
transition.

Four things it took measurement to get right, none of them guessable:

- **The grab point is AX hit-tested**, because the middle of a browser's title bar is
  a *tab* and pressing one tears it into a new window. The strip just right of the
  traffic lights is the reliable band — apps that draw their own title bar (Firefox,
  IntelliJ, Electron) still leave those buttons to the system and still keep that band
  draggable — and its geometry comes from those buttons' own AX frames.
  **The test is two-tier, and a whitelist everywhere was why this only worked with
  native-style apps.** A custom title bar reports `AXGroup`/`AXUnknown`/`AXSplitGroup`
  at every point along it, so every candidate was refused and the move failed with
  `noSafeGrabPoint` — a beep and nothing else. *Inside the traffic-light band* the rule
  is now a **deny-list** (`interactiveRoles`: buttons, tabs, radio groups, text, web
  areas, table rows…), and only there, because those candidates are derived from the
  system window buttons' own frames and their resolving is the evidence that the strip
  beside them is the system's draggable band. Everywhere else the strict `inertRoles`
  whitelist still rules; with no buttons at all tier 1 never applies. A hit element
  with **no window id** is accepted when its pid matches — a plain `AXGroup` in a
  custom title bar usually has no `kAXWindowAttribute`, and refusing that was the other
  half of the same symptom. What keeps the permissive tier safe is the deny-list plus the
  **ground truth at the end** — the desktop index *and* the window being in the new
  desktop's window list — not the pick-up check, which is only a heuristic (see the next
  bullet). The log names the **accepted** point's role and subrole, not only the
  rejected ones.
- **Pick-up needs patience, not a single check — and it is a heuristic, not a gate.**
  Looking once at 100 ms refused a TextEdit window that a longer drag picks up fine: only
  ~5 pt had gone out, around the window server's drag threshold, and AX had not caught up.
  So it keeps dragging and keeps checking (600 ms cap). And when the 600 ms expire it
  **posts the chord anyway** (2026-07-28): cmux draws its title bar from an
  `AXHostingView` and never reports the move at all, yet the identical gesture by hand —
  press that band, hold, ⌃2 — carries it fine. Abandoning there also protected nothing,
  because the press has already happened by then; the ground truth at the end (desktop
  index *plus* the window being in the new desktop's window list) is what decides, and an
  unproven hold that did not deliver reports `pressDidNotTakeHold` rather than the vaguer
  `didNotLand`. The log says `hold not proven … posting anyway`, so the two paths stay
  distinguishable.
- **Release on a timer and the desktop changes without the window.** Poll until the
  desktop index is *observed* to have changed, then hold ~250 ms more. Do not shorten
  that last hold first; it is what stops a mid-transition drop.
- **Put the window back before it travels.** Dragging it back to its start point while
  still held removes the offset ride *and* the layout's snap-back on arrival — the two
  movements that made it read as jarring. One visible change is left: the transition.

**Never recommend turning on macOS "Reduce Motion" — anywhere.** Not in onboarding,
not in the README, not in Diagnostics, not in a comment. It is a system-wide
accessibility setting that degrades every app on the machine, so trading the user's
whole desktop for one smoother transition of ours is not a trade we offer. The
transition is ours to absorb; where its length matters, that is a timing constant
with a measured number next to it.

**Anything that posts synthetic mouse events must mark them.** `DragMonitor` taps the
whole session, so the mover's drag would otherwise read as the user dragging a window
and be committed as a drop on mouse-up. Everything `SyntheticInput` posts carries a
marker in `eventSourceUserData`, and the tap skips those.

**A drop target comes from the pointer; eligibility comes from the frame.** Those
two agree on one display and disagree across a bezel, which is why dropping a window
onto another display's pane appeared to do nothing: `eligibleWindows` assigns a
window to the display holding *most of its frame*, and at mouse-up a window dragged
by its title bar is usually still mostly on the display it came from — so the
`reconcile` inside the next refresh evicted it from the space it had just been
dropped on, while the old space (which `assign` never removed it from) framed it back.
Membership is per space: an explicit assignment must remove the window from every
*other* space's stacks, and then outrank the geometry until it comes true —
`SpaceModel.claims`, released only when the frame agrees, never on a timer, because a
staged app needs several passes to get there.

**A wake, a lock and a hot-plug all need one gate, and it goes in `refresh`.** The
displays come back one at a time over several seconds and macOS moves windows
between them the whole while. `ColumnStacks.reconcile` has no geometry in it at all
— it evicts what is no longer on a space and re-adopts it into whichever pane has
the *fewest windows* — so reacting to those intermediate states scrambled the user's
panes onto whichever display was up first. Gating the display path is not enough:
the 2 s `WindowRegistry.safetyNet` poll is an independent entry point into `refresh`
and undercuts it within two seconds. Hence one `guard` in `refresh`, plus the paths
that mutate the model *before* reaching it — `activateTab`, the drag handlers, both
persistence entry points, and `handleUserMovedWindow`, which calls `detach`
directly and reads every window macOS moves as one the user dragged out.

On resume, `MembershipRehome` replaces the blind reconcile: every window joins the
current space of the display macOS put it on, in the pane nearest where it
landed (`LayoutEngine.nearestPaneID`, which unlike `paneID(at:in:)` never
returns nil for a stale y, and which now discriminates on y as well as x, so a window
lands in the *row* it came back in). Readiness — not a timeout — is what ends the pause, and
it includes **space enumeration being healthy**, or a wake mid-SkyLight-recovery
keys every layout on `degradedSpaceUUID` and writes a bogus config entry. There is
deliberately no force-resume: a dock that never comes back must not be able to
scramble anything, so the user's **Restore layout now** is the only other way out.
Only a change of display *set* pauses — resolution and Dock changes arrive on the
same notification, move no window between displays, and still refresh immediately.

**And the displays go quiet before macOS has finished moving windows.** Measured:
after a replug the app resumed 3.5 s after the last display change with every window
still in place, and macOS moved one to the reconnected display *afterwards* — where
`handleUserMovedWindow` read it as a drag out, detached it, and `reconcile` adopted
it into the emptiest pane. Hence `restoreGracePeriod` (15 s after any resume):
every refresh re-homes by geometry first, and `handleUserMovedWindow` follows the
move through `windows.notifyChanged` instead of detaching. Nothing is lost by that
— a real drag out is committed by `DragCoordinator.windowDragEnded`; this path is only its fallback.
`rehome` is idempotent and logs each window that changes space by name, because a
count alone cannot answer "why did that window end up over there".

**The status icon says nothing about the current desktop, and must not be made to.**
Tried twice. Switching on the column count was wrong once splits nest (no glyph
describes a column split into rows, and the number was only the top level). Switching
on native-vs-tabbed hits a platform limit: **one `NSStatusItem` is mirrored onto every
display's menu bar** — a single image, no API offers otherwise — so with one display
native and another tabbed, whatever it shows is wrong somewhere. Reading the menu's
`statusItem.button?.window?.screen` made it freeze on the display last *clicked* and
assert that everywhere; repointing it at `controller.activeDisplay` **also did not
work on the live desktop** and is an unresolved question — `Diagnostics → active menu
bar` prints how that resolved so the next person can check whether the identifier
tracks at all when focus moves. So: `UI/StatusItemIcon.swift` is **one drawn mark**
(a window with a two-tab strip), the same with an update dot, and `pause.rectangle` — safe to
switch on because an update and a suspension are both app-wide. Desktop state lives in the tooltip and the menu
header, which **name the display they mean** and so cannot mislead. Drawn because no
SF Symbol says "tab strip with one tab active"; built to `macwindow`'s 18×14 metrics;
two tabs, not three, because a third collapses into a dot at 16 pt. Both of those came
from rendering it and looking — if you change it, render it and look.

**Three notions of "which display".** Keyboard actions → the display owning the menu
bar. The status-item menu → `statusItem.button?.window?.screen` (never the pointer
fallback; that was why the menu described the wrong desktop). A header click → the
display that panel belongs to, and tab activation resolves the space from the
*window*. Keep them distinct — and note `setColumnCount` is reached from the *menu*,
so it resolves its display from `key.displayUUID`, not from `activeDisplay`.

**Open at login is deliberately not in the config.** `LoginItem.state` asks
`SMAppService.mainApp.status` every time, because the user can switch it off in System
Settings › Login Items behind our back; a stored flag would disagree or overrule them. And
only a copy in `/Applications` or `~/Applications` may register (`LoginItemEligibility`) —
`mainApp` registers *whichever bundle calls it*, so a `dist/` build would otherwise make
itself the login copy. Verified on the live desktop 2026-12-06 (spec item 98). Switching
it off in Login Items reads back as `requiresApproval` (box ticked, orange note), not as
unregistered; only removing the item from the list unticks it. `.notFound` is "never
registered" and reads as off — mapped to *unavailable* it disabled the box for good.

**Adding a field to a persisted type breaks every existing config.** A missing key
fails the whole decode, and a failed decode quarantines the file — discarding every
saved per-space layout. Add fields with `decodeIfPresent` + defaults (see
`LayoutMetrics.init(from:)`, `Configuration.init(from:)` and
`SpaceSettings.init(from:)`, all of which do it for every field) and add a test that
loads a config written before the field existed.
**`SpaceSettings` was the near-miss.** It had the *synthesised* decode until `layout`
was added, so adding that field would have made every existing config undecodable —
destroying exactly the layouts it was for. The lenient `init(from:)` went in first.
Note its `CodingKeys` are spelled out: supplying both `init(from:)` and `encode(to:)`
means Swift synthesises none, and the legacy keys have to stay listed for `migrate`
to find them. `pruneUnconfigured` had to learn about `layout` in the same change, or
it would have started deleting spaces the user had split but not filled.
**Removing an enum case is the same hazard**: a config naming a dropped
`HotkeyAction` would take the file down with it, hence the `Lossy` element wrapper
in `ConfigStore`, which drops an unrecognised binding and keeps the unkeyed
container in step.

**A modifier-less shortcut is allowed, and warned about instead of refused.** It was
rejected outright until 2026-07-28. The reason it was is still true — a Carbon global
hotkey *consumes* the keystroke, so a bare `T` stops the letter reaching every app on
the machine — but that is the user's call, and the blanket refusal also blocked F13 and
the navigation keys, which is what a bare binding is *for*. So `SettingsWindow` states
the cost rather than enforcing it: an orange `no modifier — this key is taken from every
app` that stands on the row for as long as the binding does, not just at the moment of
recording. **Return, Enter and Space stay refused bare** (`neverBareKeyCodes`) — losing
one of those does not cost a character, it costs the ability to work the machine,
Settings included. Escape and Delete cannot be recorded at all; the recorder spends them
on cancel and clear.

**Global hotkeys must be suspended while one is being recorded.** Carbon hotkeys
are dispatched by the window server *ahead* of the key event, so while ours are
registered, recording `⌃⌥←` fires *focus left* instead of reaching the recorder —
no view, first responder or `performKeyEquivalent` override can see a keystroke we
already own. `HotkeyManager.suspend()`/`resume()` bracket recording, wired from
`SettingsWindowController.onRecordingChanged`. `HotkeyRecorderButton` overrides
`performKeyEquivalent` as well, for a *different* reason: the window runs its
key-equivalent pass over the view tree before the first responder is offered
`keyDown`, so any other control that claims the chord takes it first.

**`moveFocusedWindow` must re-raise the moved window after the refresh.** Crossing
a pane changes the frame, so a full `refresh` is needed — but the vacated pane
now has a new active window and `reconcileZOrder` inside that refresh raises it,
activating its app and taking focus off the window the user just moved. The
re-raise afterwards is not redundant; it is what makes "the window stays focused"
true. Ordering matters: shift → refresh → raise. **And the model must ignore what the
two raises say about focus** — `raiseAfterRefresh`, used by every move and drop. Each
raise activates an app and each activation sends three focus notifications, arriving
interleaved, and the last one to land can name the window the user moved *away* from:
the tab bar then marks the wrong pane focused with the right window in front. So focus
notifications are ignored for 0.3 s after the raise, and then the real AX focus is read
once and applied.

## Testing

`swift test` covers everything in `TabPanesCore`: the inspector's box art
(`PaneDiagram`), pane geometry for 1–4 columns and for
nested trees,
fractions, header spacings, detachment overlap, centring, classification rules,
`ColumnStacks` invariants, the flat tab order (`adjacentWindow` / `shift`, both
directions, both ends, empty panes, across nesting) and where it continues on the next
display (`DisplayNeighbours`, `entryPane` / `entryWindow`), the three structural pane
edits with their per-axis caps and the close rule, membership restore, post-wake
re-homing
(`MembershipRehome`, including the no-op case that must change nothing), config
round-trip and
migration — including a config written by the *previous* build, naming hotkey actions
this build has dropped, as the guard against the quarantine hazard — and the log tail's
fixed category column.
Fixtures come from real `StackSpike list` output — keep it that way.

Everything requiring Accessibility is inherently manual. Before touching the
desktop, use **Dry Run** (menu bar or `--dry-run`), which logs every intended
mutation and applies none. `--inspect` dumps the live model read-only, and the
Window Inspector shows the same dump with a float reason per window, as a snapshot you
refresh.

When an app misbehaves, `StackSpike probe <app>` is the diagnostic — it answers
"which sequence does this app accept" rather than "did it fail", and restores the
window afterwards.

**Diagnostics and the Inspector are snapshots — there is no live timer, deliberately.**
They re-sampled every second and replaced the whole string, so scrolling or selecting while
that happened flashed, moved the scroller and lost the selection: the window was unusable
for the one thing it is for, copying text into a bug report. Auto-pausing on the first
scroll was tried and was worse in practice — the user had to track whether an update was
imminent. `TextWindowController` now holds still and offers **Refresh** (⌘R) and **Copy
all**, with a `Snapshot taken …` label so a stale reading is never mistaken for a live one.

**And a refresh must lay out before it restores the scroll.** A text view lays out lazily,
so straight after the write its frame is still the *old* text's height; scrolling to the
saved origin clamps against that stale height and the scroller publishes it — observed as
"the scrollbar jumps up and the last dozen lines are missing until I scroll". `ensureLayout`
then `sizeToFit`, then clamp the origin against the **new** height. Ask
`textLayoutManager` (TextKit 2) before `layoutManager`: reading the latter on a TextKit 2
view silently drops it into TextKit 1 compatibility mode.

**For anything about the layout, `--inspect` is the diagnostic.** `DiagnosticsReport.inspectorText()`
backs both the live Window Inspector and the CLI dump, so it pastes into a bug report.
It prints, per display, that display's current space with **box art of its pane tree**
inside the display's own section, then every window with where it actually is
(`tabbable — P3 tab 1/2`). A diagram needs a *layout*, not just stacks — membership
outlives native mode, so drawing from stacks alone would show a shape that is not on
screen. `P1`…`Pn`
number panes in reading order and that one numbering is used everywhere — diagram,
`pane N` sections, tab locators, and `pane N of M` log lines — so the three views
correlate. `DiagnosticsReport.inspectorWidth` (120) is the single width for the section
rules, the box art and the padded columns; nothing in that view wraps, so width costs
only window size. Those columns go through `String.padding(toLength:)`, which
**truncates** as well as pads — a narrow column silently cuts app names. Every section
heading, each display included, comes from `inspectorSection`, which rules *above* the
title. `PaneDiagram` lives in `TabPanesCore` and is unit-tested, deliberately: a
diagram that gets nesting subtly wrong would send someone hunting a bug that is not
there. Its two non-obvious rules are that adjacent boxes **share** a border cell
(`n` children of width `w` occupy `n·w − (n−1)`) and that border cells **accumulate
directions** rather than overwriting, so junctions come out right at any depth without
special cases.

**For a platform question, write a throwaway script and measure.** Every real bug in
this project has been settled that way and none by reasoning about it: a few lines
calling the private symbol directly, or sampling `CGWindowListCopyWindowInfo` for
owner/layer/bounds, beats an afternoon of theory. Owner name, layer and bounds need
no Screen Recording — only window *titles* do — so a probe script is cheap.

**But a plain terminal is not Accessibility-trusted, and synthetic `CGEvent` posts
from one are silently dropped.** A probe that "tested" keystrokes from a shell proved
exactly nothing and looked like a result. Check `AXIsProcessTrusted()` in the script
before believing anything that posts events; anything keystroke-driven has to be
verified from the app itself, or by hand.

The end-to-end checklist lives in the spec. Verified on the live desktop since:
desktop switching lands for real (and macOS's own shortcuts still work afterwards),
the six directional shortcuts, recording and clearing a chord, and that no panel is
drawn over Mission Control. Still unverified: multi-display layout, fullscreen
spaces, idle CPU. Verified 2026-07-28: the empty-pane placeholders, including that
they hide for the length of a drag and that real windows draw over them; and that the
real config survives retiring the two desktop-move actions — four spaces, every layout
byte-identical, no quarantine, `registered 7 hotkeys`. Verified 2026-07-29: the **disabled
`close` button** on a single-pane desktop behaves as designed (item 86; the offscreen render
is what settled the two *appearances*, so the live check was of the behaviour). Verified 2026-12-05: with
the hold limited to while the app shows another window in no pane, IntelliJ's project window still
keeps its tab while Run/Debug Configurations is up and, since the stale-snapshot fix, closing
it logs `reads as tabbable again` with no float in between (item 97c). **The action palette itself is
unverified on the live desktop** (spec items 69–83), including the widened grab point,
which is the whole reason it exists — items 71 and 72 are the ones to walk first, then 79
(a tab right-clicked on a *second* display, the case the `on display:` parameter exists
for) and 83 (middle-click close turned off must not disable the palette's `Close tab`).
**Onboarding's window level is unverified too** (item 84): that it draws over a tab bar and
survives a refresh there, that its first click works, and that the drop zones, the palette
and the restore prompt all still outrank it. So is the **header buttons' tooltip** (item 85)
and the palette's **three-region layout** — of that last, 73c is the one to walk, since it is
what the whole reordering was for: sweeping down the rail must not move the panel or the
control strip by a pixel. The status menu **no longer lists desktops** (2026-12-05):
`⌃←/→` and the palette are the two ways to switch. Verified 2026-07-27 on three displays: sleep/wake and display
unplug/replug both keep every window in its own pane, and a desktop whose `uuid` is
empty restores its saved layout through the `space-id-<ManagedSpaceID>` fallback.
Still unverified there: the restore prompt, the paused menu, and a display that never
comes back.

The **tiling tree** was confirmed working on the live desktop on 2026-07-27, the same
day it landed: the header buttons, nested splits and the drag on both axes all behave.
Schema-3 migration was verified against the real config before shipping — four spaces,
every pane count, membership count and dragged fraction identical, and identical again
after a save/reload. Still unverified for it specifically: relaunch restore of a
*nested* tree, and a wake or display replug while one is showing (spec items 66–67).
Both re-use paths that are verified for a flat row of columns, so they are a
regression risk rather than an unknown.

## Style

Match the surrounding code. Comments explain *why*, especially where the code
encodes a hard-won platform behaviour — those comments are the reason the traps
above are not rediscovered. Do not annotate the obvious.

Per the user's global rules, diff against `origin/main` with
`git diff --name-status origin/main`.
