# TabPanes — Implementation Plan

## Context

This repository is empty (only `.git` and `.claude`). We are building a new macOS app from scratch.

**The problem.** A window manager that replaces Mission Control with its own layer has no real Spaces to work with, so showing/hiding windows is simulated by moving windows around. This fails in practice: IntelliJ and Firefox don't reliably show/hide, windows render incorrectly, and switching is slow. Separately, macOS's own next/previous-space shortcut is slow and freezes user input while it animates.

**The intended outcome.** A menu-bar app that *augments* native Mission Control Spaces rather than replacing them:

- Per Space (and per display), choose **native** layout or **tabbed** layout.
- Tabbed layout is a **recursive tiling tree of panes**. Any pane can be split into
  columns or into rows, arbitrarily deep, from buttons on its own header. Caps are
  per split: ≤ 4 columns side by side, ≤ 3 rows stacked. *(Revised — this shipped
  as a flat row of 1–3 columns; see **The tiling tree**.)*
- Each pane has a tab bar at the top, one tab per window; clicking a tab activates that window.
- Popups/dialogs and user-nominated apps are **excluded** from tabbing and always float; switching to those uses standard Mission Control behaviour.
- Fast keyboard shortcuts for switching Spaces, without the animation stall.

**Key architectural decision — why the tabs render correctly.** macOS provides no API to reparent a foreign app's window into a tab container, so "tabs" must be simulated. There are two ways:

1. *Move inactive windows offscreen or minimize them* — the common approach. Offscreen windows lose occlusion-driven rendering; Firefox, Electron and JetBrains apps stop painting or repaint wrongly, and every switch forces a window move plus a re-layout. **This is the root cause of the reported bugs.**
2. *Stack all windows in a **pane** at the identical frame and change only z-order* — the active window is raised, the rest sit behind it, unmoved and on-screen.

**We use (2).** Nothing moves on a tab switch, so there is no re-layout and no offscreen-render path. Covered windows are merely occluded, which is the ordinary everyday case on macOS that every app already handles correctly. Raising is done with the public Accessibility API (`kAXRaiseAction` + app activation).

**The bundle id is `com.mangledbits.tabpanes`, and it must never change.** It is the app's
identity to macOS — settings folder, Accessibility grant, login item — so changing it after a
release would cost every user all four.

## Decisions taken

| Decision | Choice |
|---|---|
| Language | Swift + AppKit (`LSUIElement` menu-bar agent) |
| SIP | **Stays fully enabled.** No Dock scripting addition, no code injection, no sudoers entry, no Reduced Security. |
| Space switching | macOS's own Mission Control shortcuts, at the chords read from `com.apple.symbolichotkeys`: a direct `Switch to Desktop N` jump where one is bound, otherwise stepping with `Move left/right a space`. **Revised** — `CGSManagedDisplaySetCurrentSpace` was the planned primary and has been removed: it updates CGS bookkeeping without moving the window server, desyncing the display and breaking macOS's own switching. See `Platform/SpaceSwitcher.swift`. |
| Tab unit | One tab per window |
| Layout unit | A recursive tiling tree of panes, splittable on either axis. Caps are **per split node**: ≤ 4 horizontal children, ≤ 3 vertical. Leaves carry a stable `PaneID` — positional indices cannot survive an insert. |
| Exclusions | Non-standard windows (dialogs/panels/popups) always float; plus a user-editable per-bundle-ID exclusion list |
| Displays | Multi-display from day one |
| Permissions | Accessibility only. **No Screen Recording** — window titles come from AX `kAXTitleAttribute`, not `kCGWindowName`. |

Private APIs are a *stability* risk (they can break on OS updates), not a security one. Every private symbol is resolved via `dlsym` at launch so a missing symbol degrades to a fallback instead of crashing.

## Step 1 — Commit this spec into the repo

Before any code, persist this plan inside the project so it is version-controlled alongside the implementation:

1. Create `specs/` in the repo root.
2. Write this plan to `specs/tab-panes.md` (verbatim content of this document).
3. `git add specs/tab-panes.md` and commit on a working branch (the repo is currently on `main` with a clean tree and no commits beyond the initial state — branch first, per convention).

Keep this spec updated as decisions change during implementation; in particular, record the Phase 0 spike results and any per-app quirks discovered.

## Phase 0 — Validation spike (do this first, do not skip)

The entire premise rests on one unproven hypothesis: **that same-frame z-order stacking keeps IntelliJ and Firefox rendering correctly.** Prove it before building anything else.

A throwaway command-line tool that:
1. Takes two window IDs, resizes both to the same rect via AX.
2. Alternates raising them 50 times with `kAXRaiseAction` + `NSRunningApplication.activate`.
3. Logs latency per switch.

Test with IntelliJ IDEA, Firefox, Safari, Terminal, and an Electron app. Confirm: no blank/stale frames, no re-layout flicker, switch latency comfortably under ~50ms.

If a specific app fails here, that app needs a per-app quirk strategy — and it is far cheaper to learn that now than after the layout engine exists.

### Phase 0 results — 2026-07-25

**Gate: PASS.** Run on a three-display setup, `IntelliJ IDEA` + `Firefox`,
100 switches:

| | |
|---|---|
| failures to reach front | **0** |
| min / median / p95 / max | 12.9 / 28.3 / 39.2 / 45.8 ms |
| frame drift | none — no window moved or resized itself on raise |
| visual check | switching worked, no blank frames, stale content or flicker |

Well inside the <50 ms gate, and the median is an *upper* bound because it
includes the `CGWindowListCopyWindowInfo` polling used to confirm the window
really reached the front.

**The critical case was exercised.** IntelliJ took the exact rect
(`1266,699 2533x1127`); Firefox ended at `1266,1133 1834x693`, which lies
entirely *inside* IntelliJ's rect. So raising IntelliJ left Firefox **fully
occluded** — `occlusionState` goes invisible, precisely the condition that breaks
offscreen-based tabbing — and Firefox rendered correctly when raised again. That
is the hypothesis, confirmed for the app the project was motivated by.

The spike now reports this explicitly ("occlusion coverage") and adds a caveat to
its verdict when a participant is never fully covered, because a partially covered
window is a much weaker test: macOS only marks a window occluded when *none* of it
is visible.

#### Follow-up runs — both complete

**IntelliJ fully occluding IntelliJ (the sharpest form of the test): PASS.** Two
IntelliJ windows, both took the exact rect, each fully covered by the other, 100
switches, 0 failures, 22.3 ms median, no drift, no blank frames. The hypothesis is
now proven for the hard case, not just inferred.

**Firefox: diagnosed.** `probe` produced the decisive result:

| strategy | size | position |
|---|---|---|
| size only | ✓ 2533×1127 | — not requested |
| position only | — not requested | ✓ 1266,51 |
| size then position | ✗ reverted | ✗ 485 |
| position then size | ✓ | ✗ reverted to 1133 |
| size, position, size | ✓ | ✗ reverted |
| unzoom, then position then size | ✓ | ✗ reverted |

Firefox is not refusing anything: **it applies each write correctly on its own,
and loses one of them when both arrive together.** The give-away is the position
it lands on — `size then position` produced y=485 with height 693, whose *bottom*
edge (1178) is exactly the target's bottom edge. Firefox computed its new origin
from the height it was *asked* for while keeping the height it *has*, i.e. the
second write was evaluated against state from before the first landed. The same
signature appears in the earlier run (bottom 1826 = that target's bottom). It is
also not a zoom or a min-size problem: `zoomed false`, `size settable yes`.

This is what made every Firefox window fill only half its column vertically.

**Fix: a staged strategy.** The two writes have to be separated in *time*, and
that cannot be done by blocking the main thread. `FrameStrategy.staged` therefore
sets **one attribute per verification pass** — whichever is currently wrong — with
the 0.35 s pass timer providing the gap. It is the last rung of the ladder, so
only apps that need it pay for it, and it is bounded at four staged passes before
falling back to centring. While a window is mid-sequence, ordinary refreshes skip
it, because writing both attributes at once is the exact thing being avoided.

Still a hypothesis until it is seen working: the probe proves each write succeeds
alone, not that a delayed pair survives. `probe` now also tries
`size, settle, position`, `position, settle, size` and
`size, settle, position, settle, size`, which answers that directly.

### Known per-app quirks (found in Phase 0)

These are the reason `Placement` is more careful than "set the frame and check it":

- **Terminal quantises to character cells.** Asked for 2533×1127, settled at
  2536×1120. It will *never* report the exact rect, so an equality check would
  re-resize it on every single refresh. `Placement` now remembers where each app
  settled for a given target and treats that as done.
- **Firefox loses one of two frame writes that arrive together.** Each write
  succeeds alone; together, only the last one sticks and the other reverts, with
  the origin computed from the size it was asked for rather than the size it kept.
  Handled by the staged strategy above. A second, separate lesson from the same
  app: an immediate read-back after an AX write cannot be trusted, so the spike
  settles before judging and the app verifies on a later pass.
- **Consequence for drag detection.** "Frame differs from target" was being used
  to mean "the user dragged this window out of its column". Against these two apps
  that would eject windows for doing nothing wrong. Detachment is now measured as
  overlap: a window is out of its column only when less than 60 % of it still lies
  inside the column rect (`LayoutEngine.isDetached`, unit-tested with the exact
  frames observed above).
- **cmux exposes its internal panes as separate `AXDialog` windows** at real sizes
  and positions (e.g. 3039×845 and 2522×1358), alongside one real
  `AXStandardWindow`. The classifier already floats them — only the standard
  window is tabbable, which is correct. Additionally, focusing one of those panes
  now resolves to the app's column window, so working inside cmux keeps cmux's tab
  selected instead of clearing the selection. The same mapping means keyboard
  actions such as "move window to column 2" act on the app's real window rather
  than a pane or a dialog.
- **IntelliJ's project window reports `AXDialog` for as long as one of its dialogs is
  up** (*Run/Debug Configurations*, 2026-12-05) and `AXStandardWindow` again once it
  closes — every time, confirmed by the hold's own log line. The dialog itself reports
  `AXStandardWindow` and is floated by its title bar (no fullscreen button, minimize
  disabled). So a pane member keeps its tab through the shape reasons a modal can flip —
  subrole, dialog title bar, not resizable (`WindowClassifier.keepsMembership`) — but
  **only while its app shows another on-screen window outside every pane**, read from the
  window server because a sheet is not among the app's AX windows. Without that the hold
  never ended. A held window is not framed (`Placement.heldThroughFlip`): its attributes
  are the dialog's, and a refused frame would teach the whole app a strategy. The
  wake re-home honours the hold too, or a blocked member was scrambled by `reconcile`.
  **Ending the hold re-reads the window first**: the window server drops the closed
  dialog before the owner's cached snapshot is refreshed, so with the dialog gone the
  snapshot still said `AXDialog` and both IntelliJ windows were floated out of their
  pane for one refresh (observed the first time the gated hold ran). The fresh read
  then says `AXStandardWindow` and the hold ends as `reads as tabbable again`.
- **Some AX elements report window id 0** (status items and helper elements, e.g.
  cmux's `Item-0`). They are not addressable windows; both the app and the spike
  now skip them.

### Phase 0 tooling notes

`Sources/StackSpike` implements the spike, with more measurement than the plan
called for:

- resolves `_AXUIElementGetWindow` and reports it if missing;
- `stack-spike list` inventories every window with subrole, resizability and frame,
  which doubles as the source of the classifier's test fixtures;
- frames each participant with the same size-then-position/verify/retry logic the
  app uses, and reports any app that **clamped** the rect;
- measures latency as *time until the window actually reaches the front of the
  window-server z-order*, not just the time the AX call took;
- re-reads every frame after each switch to detect apps that **move or resize
  themselves on raise** — an automatable proxy for "a re-layout happened";
- prints a PASS/INVESTIGATE verdict against the gate (0 failures, median <50ms,
  no frame drift).

**This gate cannot be closed automatically.** The tool needs Accessibility
permission granted to the terminal running it, and the decisive check — no blank
frames, no stale rendering, no flicker — is a human looking at the screen, since
this project deliberately never asks for Screen Recording.

```bash
swift build --product StackSpike
./.build/debug/StackSpike list
./.build/debug/StackSpike stack "IntelliJ IDEA" "Firefox" --iterations 50
```

Pass `"#<windowID>"` from the `list` output to pick a specific window when an app
has several.

### Platform findings so far (macOS 26, Darwin 25.5, verified via `--diagnostics`)

- All four SkyLight symbols resolve: `CGSMainConnectionID`,
  `CGSCopyManagedDisplaySpaces`, `CGSManagedDisplaySetCurrentSpace`,
  `CGSCopyActiveMenuBarDisplayIdentifier`. `_AXUIElementGetWindow` also resolves.
- `CGSCopyManagedDisplaySpaces` reports `Display Identifier` as a display **UUID**,
  not the literal `"Main"` that older releases used. Both are handled.
- **Some long-lived spaces report an empty `uuid`.** Observed on a three-display
  setup: the oldest space on one display had `ManagedSpaceID` 1 and `uuid` `""`.
  Config keyed on an empty UUID would make every such space collide on one entry
  and overwrite each other's layout, so `SkyLightBridge` falls back to
  `space-id-<ManagedSpaceID>` when the reported UUID is empty.

## Architecture

Swift package / Xcode project, `LSUIElement` agent app. Suggested layout:

```
TabPanes/
  App/            AppDelegate, menu-bar controller, permissions onboarding
  Platform/       SkyLightBridge, AXBridge, DisplayRegistry, HotkeyManager, EventTap
  Model/           SpaceRegistry, WindowRegistry, WindowClassifier
  Layout/         LayoutEngine (pure), Placement, SpaceConfig
  UI/             TabBarPanel, TabStripView, DropZoneOverlay, SettingsWindow
  Persistence/    ConfigStore
Tests/            LayoutEngineTests, ClassifierTests, ConfigStoreTests
```

### `Platform/SkyLightBridge.swift`
Resolve by `dlsym` on `/System/Library/PrivateFrameworks/SkyLight.framework`, each wrapped in an optional-returning Swift function:
- `CGSMainConnectionID()`
- `CGSCopyManagedDisplaySpaces(cid)` — read-only; per-display space list, space IDs, UUIDs, and each space's window IDs. Works with SIP on.
- `CGSManagedDisplaySetCurrentSpace(cid, displayUUID: CFString, spaceID)`
- `CGSCopyActiveMenuBarDisplayIdentifier(cid)`
- `_AXUIElementGetWindow(element, &wid)` (HIServices) — maps `AXUIElement` ↔ `CGWindowID`

Display UUID string via `CGDisplayCreateUUIDFromDisplayID` + `CFUUIDCreateString`.
Expose `var isAvailable: Bool` per symbol; the app must remain fully functional in tabbed mode with *all* of these unavailable (only space switching and space-identity persistence degrade).

### `Model/SpaceRegistry.swift`
- Enumerate spaces per display from `CGSCopyManagedDisplaySpaces`; fall back to "current space only" if unavailable.
- Observe `NSWorkspace.shared.notificationCenter` → `activeSpaceDidChangeNotification` (public) and `NSApplication.didChangeScreenParametersNotification` for display changes.
- Config is keyed by **(display UUID, space UUID)** so it survives reboots and display reconnects.

### `Model/WindowRegistry.swift`
- Inventory from `CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)` — window ID, owner PID, bounds, `kCGWindowLayer`.
- Per-app `AXUIElement` + `AXObserver` for: `kAXWindowCreatedNotification`, `kAXUIElementDestroyedNotification`, `kAXWindowMovedNotification`, `kAXWindowResizedNotification`, `kAXFocusedWindowChangedNotification`, `kAXWindowMiniaturizedNotification`, `kAXTitleChangedNotification`.
- Titles and subroles from AX. App icons from `NSRunningApplication.icon`.
- **A rename is followed, and redraws only the headers** (2026-12-24). Until then nothing
  observed `kAXTitleChangedNotification`, and a title was re-read only by a full snapshot,
  which no rename triggers — so a tab kept the title its window had when first seen. VS Code
  showed it, retitling on every editor switch (`README.md` stayed on a tab long after another
  file was open). The handler re-reads the title alone and calls `onTitleChanged`, not
  `onChange`: a title is no reason to re-lay-out, and terminals retitle on every command.
  The controller redraws the headers 0.1 s after a burst stops, and only for a window in a
  pane.

### `Model/WindowClassifier.swift`
Tab-eligible only if: `kAXSubrole == kAXStandardWindowSubrole`, `kCGWindowLayer == 0`, resizable, not fullscreen, and the owning bundle ID is not in the exclusion list.

Everything else — `AXDialog`, `AXSystemDialog`, `AXFloatingWindow`, sheets, non-resizable panels, unknown subroles — is **floating**: never framed, never stacked, and given a tab only by the *floating tabs* setting (see *A tab for a floating window*). This directly covers the "popups for applications excluded from tabs" requirement, and the exclusion list covers "specific applications always float."

### The tiling tree — `Layout/PaneTree.swift`

Columns became a recursive tree on 2026-07-27. It is the largest change in the
project so far, because it replaced the layout model at its root: everything that
was keyed by a column integer is now keyed by a pane.

```swift
struct PaneID: Hashable, Codable { let raw: String }

indirect enum PaneNode {
    case leaf(PaneID)
    case split(axis: PaneAxis, fractions: [Double], children: [PaneNode])
}
enum PaneAxis: String { case horizontal, vertical }
```

`horizontal` = children side by side (columns); `vertical` = children stacked (rows).

**The axis names the arrangement, not the cut.** The user-facing labels run the
other way: "Split horizontally" puts a new pane *below* this one, which is a
`.vertical` split here. This trips everyone, including us; it is called out at
`PaneAxis` and at every call site.

**Why leaves need stable identity.** Membership, focus, the drop target, the
per-pane tab submenus and the persisted layout are all keyed by pane. Inserting a
split renumbers every position after it, so a positional key would silently
re-point all five at the wrong pane. A `PaneID` never moves, so an insert anywhere
leaves every existing reference correct — and the only place that still counts
positions is the deliberately-positional view used by migration, by the log lines
("pane 2 of 3") and by carrying a window to another desktop, where the target
desktop's pane ids do not exist at the source.

**`ColumnStacks` was re-keyed, not rewritten.** Its dedupe, `repairActive` and
"removing the active tab reveals its neighbour" rules are subtle and tested, and
this is the one place membership invariants live. `stacks: [[WindowID]]` became
`panes: [PaneID: [WindowID]]`, `active: [WindowID?]` became `[PaneID: WindowID]`,
and the tree came along to supply the ordering. Every method survived with a
`PaneID` in place of the column `Int`. The class keeps its old name because it is
still the same thing. Its invariants gained one: **exactly one `panes` entry per
leaf and none for anything else**, so two stacks with the same membership compare
equal however they were built.

`allWindows` is an **in-order walk of the leaves** — depth first, children in order
— which reads as left-to-right then top-to-bottom. The flat tab order the keyboard
shortcuts walk therefore keeps its documented meaning for free, `shift`'s deliberate
asymmetry of stepping into an *empty* pane included.

**Caps are per split node, by axis** (`PaneAxis.maximumChildren`: horizontal 4,
vertical 3). This is an interpretation, and worth stating: "max 4 columns" has no
single meaning once splits nest, and two nested horizontal splits can put more than
four panes side by side in aggregate. Local and enforceable at the point of the
gesture beats a global count no insert can check. Tree *depth* is capped at 6 as
well, enforced when a persisted tree is converted — a hand-edited or corrupt file
must not be able to produce a layout the tiler then has to cope with.

#### The three structural actions

One rule each, applied to the pane whose button was pressed.

These three, plus the divider drags, are the **only** way to shape a space. The
status menu's "Columns → 1…4" submenu is gone: it was the only way before the header
buttons existed, and it is now both redundant and destructive — "make N columns"
rebuilds the root as a flat row, so choosing it would silently throw away every
nested split. A fresh tabbed space still starts at `SpaceSettings.default`'s two
columns, which is where the buttons take over.

**Add column / split horizontally** are one function, `insertLeaf(after:axis:id:)`,
called with `.horizontal` and `.vertical`. If the pane's parent already splits on
that axis the new empty leaf becomes its next sibling and takes **half of that
pane's own share**; otherwise the pane is wrapped in a new split of
`[pane, newLeaf]`. Both mean "a new empty pane immediately after this one, taking
half of its box", which is what makes two columns become three at the top level and
is the recursive behaviour everywhere else. Halving only the pressed pane is what
keeps every other pane at the size the user dragged for it.

Only the sibling path can hit a cap (wrapping always produces two children); only
wrapping can exceed the depth limit. Either refusal returns `.atCapacity`, which
`TabController` turns into an `EdgeFeedback.beep()` — the user asked for something
reasonable and a silent no-op reads as a dropped click.

**Close/collapse** removes the leaf and merges its tabs into the **previous leaf in
flat order, or the next if there is none**. That single rule covers every case the
request described: for a row the previous leaf *is* the row above, and for a whole
column it *is* the column to the left. When the leaf's parent drops to one child the
parent collapses into that child — ordinary tiling-tree behaviour, and what makes
recursion tidy up after itself. The removed leaf's fraction goes to the sibling that
takes its place (the previous one, or the next when it was first); in the common case
that is the same pane that absorbed the tabs. Refused, and the button hidden, when
the tree is a single leaf.

### `Layout/LayoutEngine.swift`
Pure, no AppKit calls, fully unit-testable. Input: display visible frame, the pane
tree, and the ordered window stack per pane. Output: target frame per window + which
window is active per pane. All windows in a pane receive the *identical* rect.

**`compute` is a recursive tiler.** It subdivides a rect by the node's axis and
normalised fractions, recurses, and emits one `LayoutResult.Pane` per leaf. The last
child of every split absorbs the rounding remainder, so children always tile their
parent's box exactly. `usableArea`, `normalizedFractions`, `effectiveColumnGap` and
`centered` are reused unchanged. The per-pane vertical stack below is applied inside
**every leaf**, so a pane split into rows gets a header on each row, each labelling
only the windows beneath it.

**Vertical metrics.** A pane's budget is consumed top-down, each step clamped to
what remains so no setting can invert a rect:

    outerPadding          margin around everything
    headerTopSpacing      space above the tab bar
    tabBarHeight          the tab bar itself
    headerBottomSpacing   space between the tab bar and its windows
    …windows fill the rest

The two header spacings are separate settings because they do different jobs: one
sets the header off from the top of its pane, the other sets it off from the
windows it labels. A single padding cannot express both. The pane *rect* still
spans the full pane height regardless, so drop zones and hit-testing cover the whole
pane. Both default to 0, so the layout is unchanged until they are set.

`LayoutMetrics` decodes leniently (`decodeIfPresent` with defaults). Adding a field
to a `Codable` that is nested inside the configuration would otherwise make every
existing config file fail to decode, and a failed decode quarantines the file —
taking every saved per-space layout with it.

**Resolving a point to a pane.** The two column-index helpers became
`paneID(at:in:)` (a *drop* target from the pointer; nil outside the tiled area, so
`DragCoordinator.windowDragEnded` can tell "dropped elsewhere" from "dropped in a gap") and
`nearestPaneID(to:in:)` (where macOS actually left a window; most overlap, then
nearest centre, and never nil for a non-empty tree). Both keep their old semantics
and both now discriminate on **y as well as x**, which is what makes a drop land in
the *row* the pointer is over rather than anywhere in the column. With a single row
of columns the distance test reduces to the x-distance it always was, so the flat
behaviour is unchanged.

**Resizable panes, on both axes.** `fractions` used to live in `SpaceSettings` and be
fed to `compute` separately. It now lives **in the tree**, on each split node, which
removes the second source of truth: nesting would otherwise need a fractions array
per node keyed by path.

- `LayoutEngine.minimumDividerGap = 6`, and it floors the gap on **either** axis:
  the effective gap for a split with more than one child is
  `max(metrics.columnGap, 6)`; the stored setting is never rewritten, only the
  effective value. The **non-overlap guarantee does not come from this number** —
  the divider's grab band fills the gap exactly, so at any non-zero width it lives
  entirely *between* the panes and can never sit over a window's edge, its
  scrollbar or its resize corner, as true for a row boundary as for a column one.
  The floor is purely an ergonomics choice: enough band to hit with a pointer. It
  was 12, which is why the default `columnGap` of 8 never took effect and every
  boundary ate 12 pt; at 6 the configured setting is what the user sees, and
  "Gap between panes" in Settings is the knob. A leaf has no split and so no gap
  term. **Since 2026-12-06 the floor is also the default and the knob's minimum**
  (`columnGap` 6, `outerPadding` 4): a value below 6 was stored and changed nothing
  on screen, so Settings stopped offering one, and a config still holding one shows
  as 6. The tab bars' `minimumPaneBreak` (was 8) is the same constant, so at the
  smallest gap a header is as wide as the windows under it.
- `LayoutResult.Divider` is `{ axis, path, index, rect, nodeRect, fractions,
  leadingRect, trailingRect }` — one per adjacent sibling pair, at **every** level.
  `path` addresses the split node so a commit can write the new fractions back to
  it; `nodeRect` and `fractions` are that node's own box and shares, carried on the
  divider so a commit needs nothing else and the tiling arithmetic is derived once
  rather than twice in places that can drift; `leadingRect`/`trailingRect` are the
  two boxes the drag preview outlines.
- `usableArea(_:metrics:)` is extracted and public, so `compute` and the drag maths
  share one definition of the rect the tree tiles rather than each rebuilding the
  outer padding.
- `fractions(_:afterDraggingDivider:to:axis:in:metrics:)` is the whole of the drag
  maths, and it is pure. Only the two adjacent siblings change and their combined
  extent is preserved, so panes further along never shift out from under the
  pointer. Both sides clamp to `minimumFraction` (0.12), so a divider dragged off
  the edge stops rather than collapsing or inverting a pane. `in:` is the split
  node's box, not the display's usable area — that is the difference that makes a
  nested drag compute against its own parent.
- `dividerRange(_:index:axis:in:metrics:)` gives the same clamp as a range, so the
  ghost line drawn during a drag cannot promise a split the commit would refuse.
- The generalisation to a second axis was almost free: `DividerGeometry` already
  derived everything from one axis's extents, so it ports by swapping width for
  height and minX for minY.

**Decision taken during implementation — tab order is separate from z-order.**
The obvious model is "front of the stack is the active window", but it fails twice
over: tabs reshuffle themselves every time you click one, and cycling forward
repeatedly just toggles between the two most recent windows instead of visiting
every tab. `ColumnStacks` therefore keeps two things apart: a **stable** per-pane
tab order, and an explicit **active window** per pane. Only the active window
changes on a tab switch. `LayoutInput` takes both, plus the tree.

**`ColumnStacks.resize(to:)` refuses a shape change, deliberately.** A divider drag
and a size reset both hand it a whole new tree, and both only ever change fractions.
The general "adopt any tree" version is one line away and the difference between them
is a *silent* loss of membership — so the constraint is in the name and checked
rather than assumed. Changing the shape goes through `insertPane` or `closePane`,
which move the affected windows explicitly. (This replaced a `setTree` that folded
orphaned windows into the last leaf. That fold existed only for the removed "make N
columns" action; leaving it would have left an untested path that quietly decides
where a window goes.)

### `Layout/Placement.swift`
- Apply frames via `AXUIElementSetAttributeValue` for `kAXPositionAttribute` / `kAXSizeAttribute`. Set size before position, then verify and retry once — some apps clamp to a minimum size.

**Revised after Phase 0 — a learned strategy ladder.** "Set size then position and
retry once" is not enough: Phase 0 found three different behaviours across three
apps. `Placement` now:

1. frames with the strategy known to work for that app (default: size, then position);
2. on the delayed verification pass, climbs a ladder of alternatives —
   position-then-size, size-twice, and unzoom-first — one strategy per pass, each
   tried at most once per target;
3. **remembers the winner per bundle id**, so a quirky app costs extra AX
   round-trips once rather than on every layout, and the quirk table is built from
   what actually worked instead of from a hard-coded list. Diagnostics shows it.
4. if every strategy is exhausted, **centres the size the app will accept inside
   its column** (`LayoutEngine.centered`). This matters for the stacking property,
   not just looks: a centred undersized window is wholly inside its column, so
   full-size column-mates still occlude it completely.
   **Centring is terminal**: the window leaves the stubborn set there whether or not
   the centred origin sticks, and `settledFrames` stops `setFrame` re-asking for the
   same target. It used not to be, and a window *larger* than its pane cannot be
   centred — the origin would put its top above the menu bar and macOS clamps it back
   — so the verification loop re-centred and logged `centred instead` every 0.35 s,
   twelve passes after every refresh (IntelliJ, 1040 pt tall in a 502 pt pane,
   2026-12-05). Such a window is now logged once as `left where it landed`. It still
   appears under "still not filling their column" in Diagnostics, which reads
   `Placement.unfilledWindows` rather than the stubborn set.
- **Tab activation moves nothing**: `AXUIElementPerformAction(window, kAXRaiseAction)` then `NSRunningApplication.activate()`. Also set `kAXMainAttribute`/`kAXFocusedAttribute` on the window.
- Suppress the app's own AX move/resize notifications while we are applying frames, to avoid feedback loops.

**Manual window sizes are a deliberate exception.** A user resize inside a column
was already tolerated — `handleUserMovedWindow` only detaches below 60% overlap —
but the size survived only until some *unrelated* refresh (a window opening, a
space switch, a settings change) re-applied the column frame and snapped it back.
That is now the intended behaviour instead of an accident:

- `Placement.manuallySized` holds the windows the user has hand-resized in place.
  `setFrame` returns early for a marked window, before the `settledFrames` check.
  `forget` and `forgetAll(except:)` clear the mark, so a closed or detached window
  leaves nothing behind. Session-only, not persisted: a hand resize is a temporary
  "let me see this one thing", not a layout decision.
- **Consequence, stated plainly:** a window the user makes *larger* than its column
  is no longer fully occluded by its column-mates and will peek out from behind the
  active tab. That is a user-initiated, visible exception to the one invariant, and
  **refit is its repair**. The invariant itself — that *we* never move a window on a
  tab switch — is untouched.
- **Refit** clears the mark and then calls `forget`, which drops `settledFrames`,
  `attempts` and `stagedPasses` together. That restarts the strategy ladder from
  the top, which is exactly what asking for a refit means: ask again properly,
  rather than believing an earlier "this is the best it will do" measured against a
  target that no longer applies.
- **Marking is guarded by `matchesLastApplied`.** Apps emit move and resize
  notifications after our own writes have been un-suppressed — Terminal settles on
  its character-cell grid, Firefox lands a staged write late. Neither is the user
  reaching for the resize corner, and treating them as one would leave a refit
  button showing on a column nobody touched.
- Refit is offered by the column header (see below), and for a whole space by the
  status menu's **Refit all windows**, alongside **Reset column widths**.

### `UI/TabBarPanel.swift`
One borderless `NSPanel` per **band** of pane headers with `styleMask: [.nonactivatingPanel]`, `collectionBehavior: [.canJoinAllSpaces, .transient, .ignoresCycle]`, `level: PanelLevel.tabBar`, `hidesOnDeactivate = false`.

Today's two-column header, for reference:

![Two-column tab bar](images/tab-bar-two-columns-2026-07-27.png)

`.canJoinAllSpaces` means **one panel serves every space** on its display — its content is re-rendered on space change to reflect the current space's panes. This avoids needing private APIs to assign windows to specific spaces. Hide the panel entirely when the current space is in native mode or is a fullscreen space.

**One panel per band of headers, not one per display.** These were the same thing
until panes could stack into rows. With rows, the union of every header runs from
the top row's strip down to the bottom row's — across most of the display — and a
panel that large sits above every window at `PanelLevel.tabBar`, relying on clicks
in its transparent middle reaching the window underneath. That is precisely the bet
`ColumnDividerPanel` refuses to make, for the same reason. Panels are therefore
pooled per display and `Furniture.showTabBars` groups the pane models by
`tabBarRect.minY`, one panel per distinct height; each is never more than a strip
tall, so it can only intercept clicks where a header actually is. There is a second
reason: `TabController.isCoveredByOurPanels` answers "is this point over our
furniture" from panel *frames*, and a panel spanning the whole tree would report
most of the display as obstructed, leaving the desktop-move gesture nowhere to grab.

`.nonactivatingPanel` is essential: clicking a tab must not steal focus from the window being raised.

**Tab state is read from the live column model, never from the cached layout.**
Activating a tab changes which window is raised without recomputing geometry, so
the layout's copy of "active" is stale the moment a tab is clicked. Reading it was
why the highlight never moved in the first real session.

**One header per pane, not one bar.** The panel spans every pane in its band, but its
background must not: a single continuous vibrant bar painted across the layout gap
makes two panes read as one header. The panel root is transparent and each
pane gets its own rounded vibrant backing view, so the break between headers is
genuinely see-through. If the configured gap is smaller than 8pt the headers
are narrowed slightly so a break always shows. Clicks landing in a break pass
through to the window underneath rather than being swallowed by the panel.

Each of those backing views is `.titlebar` / `.behindWindow` at `alphaValue = 0.8`, so
a little of the real desktop reads through the frosted plate — a vibrancy material
frosts what is behind it but does not show it, whatever its thickness, so the alpha is
the only knob that does this. The alpha is on the *background* view and deliberately
not on the panel: `contentStrip` is a sibling rather than a child, so the tabs, glyphs
and separator stay fully opaque and legible while only the plate behind them thins out.
`.headerView` was the original material; `.titlebar` at 0.8 is the combination that
was arrived at by looking at it, which is the only way to settle a vibrancy question.

**Three highlight levels, not two.** The active tab of the focused pane is drawn
at full accent strength; the active tab of every *other* pane is drawn dimmed
with a hairline border; everything else is muted. Each pane must keep saying
which of its windows is in front — that is what its tab bar is for — while still
making it obvious which pane you are working in. The focused pane also gets a
faint accent wash behind its whole strip. When nothing has been clicked yet (a
freshly restored layout), the focused pane falls back to whichever pane owns
the front-most window, so no pane is left looking inert.

The palette, all of it tuned by rendering it over a real desktop rather than reasoned
about:

| | |
|---|---|
| active tab, focused pane | `controlAccentColor` 0.70, white text |
| active tab, other pane | `controlAccentColor` 0.20 + a `controlColor` 0.70 hairline, `labelColor` text |
| hovered tab | `labelColor` 0.30 |
| inactive tab | `labelColor` 0.20, `labelColor` text, icon at 55% |
| empty pane | `labelColor` placeholder text |

Inactive tabs are a tint of `labelColor` and deliberately **not** `controlColor`, which
is a near-opaque light grey that reads as a raised, lit chip on top of the vibrant
header — a row of those out-shouted the single active tab. The tint darkens in light
mode and lifts in dark mode.

The whole set is flatter than it first shipped: the accent fills came down (0.95 → 0.70
and 0.30 → 0.20) and the inactive states came up (0.07 → 0.20, with full `labelColor`
text rather than `secondaryLabelColor`). Behind a plate that is now 20% transparent an
inactive tab at 7% was barely a tab at all, and a 0.95 accent fill on top of that was
the only thing on the strip the eye could find. The *ordering* — focused-active,
other-active, hovered, inactive — is what has to hold; the exact alphas are a matter
of taste over a given wallpaper, and the hairline on the dimmed active tab switched
from accent to `controlColor` for the same reason.

**A pane with no tabs says so, per pane.** An empty header is indistinguishable from
a broken one, so `drawEmptyState` puts a placeholder in it — drawn once per empty
pane, never once for the whole bar, because with separate headers a single centred
message lands in the wrong place. Three tiers by what fits: `No windows, drag some
windows into this pane`, then `No windows`, then nothing at all, since a clipped or
overlapping message is worse than a bare strip. It is drawn into what is left after
the reserved slots (the same `reservedButtonWidth` the tab row is clipped to) so it
can never run under a button, and at full `labelColor` — `tertiaryLabelColor`
disappeared once the tabs around it went to full strength.

**The header is a control surface: five buttons in a permanently reserved area** (four until
2026-12-13, which is what the numbers below describe).
Left to right, in fixed 20 pt slots at the trailing edge of every pane header:

| | | |
|---|---|---|
| `floating` | `macwindow.on.rectangle` | A menu of the apps with an untabbed window on this desktop, to bring one forward |
| `refit` | `arrow.down.right.and.arrow.up.left` | Put this pane's windows back on the pane frame |
| `addColumn` | `rectangle.split.2x1` | A new empty pane immediately to the right |
| `splitHorizontal` | `rectangle.split.1x2` | A new empty pane immediately below, splitting only this pane's box |
| `close` | `xmark` | Remove this pane; its tabs go to the neighbour |

**All four slots are reserved unconditionally, whether or not the button in one is
drawn.** `close` is absent on the only pane, and that must not reflow the other three.
Reserving the space and leaving a slot empty is
what makes the positions stable enough to build muscle memory on. An empty slot
does not swallow its click either — it falls through to the header, which selects
the pane.

**Slots are 22 pt, up from 20** (2026-07-28), which is a padding change and only that:
the glyph stays 16 pt and the breathing room between two of them goes 4 pt → 6. The
glyph's inset is therefore its own constant (`buttonGlyphInset`, 3) rather than being
folded into the slot width — widening the slot alone would have grown the glyph and left
the gap exactly where it was. The cost is 8 pt off the tab row, since
`reservedButtonWidth` feeds its clip limit.

**`refit` is always drawn** (2026-07-28). It used to appear only when something in the
pane had been hand-resized, which left a hole in the *middle* of the group the rest of
the time — the reservation keeps the other buttons still, but an empty slot with buttons
either side of it reads as a missing button rather than as a kept space. Refitting a pane
that is already fitted does nothing at all, so there was never a case to protect.

What that visibility used to carry, the **chip carries now**: `refit` is drawn white on a
dark accent chip while a window in the pane has a size set by hand, and as a plain glyph
otherwise. It was an accent-coloured glyph until 2026-12-13; see *The way back to a window
with no tab* below for why that could not be read. Hover is the plain, brighter accent.
Keeping the signal matters — a window resized *larger* than its pane is no longer fully
occluded and peeks out from behind its tab-mates, which is deliberate and visible, and this
button is the repair. Nothing else on screen says so.

**`close` is drawn disabled on the only pane** (2026-07-29), so every slot always holds a
button and the reservation is left with only its original job — keeping the group's
footprint fixed, so nothing about a button's state can reflow the tabs.

It was hidden until then, and the defence was that closing the only pane is an action the
model *forbids* rather than a harmless no-op like refitting a fitted pane, so drawing the
button would invite a click that can only be refused. The premise holds; the conclusion did
not survive looking at it. A plate with three glyphs and a gap at the trailing edge reads as
a button that failed to render, not as one that does not apply — the same misreading the
mid-group hole produced, only moved to the end. And a control the user can *see* is refused
is ordinary; a control that is silently missing is a bug report.

Drawing it also gives the refusal somewhere to state its reason, which an absence never
had: `HeaderButtonKind.disabledReason`, shown in the same `HeaderTooltipPanel` the other
three use, phrased out of the enabled label's own words — *Close this pane, its tabs go to
the neighbour* becomes *The only pane — there is no neighbour for its tabs*. That is the
rule the palette already follows where it names *why* a desktop row is dead instead of
merely dimming it.

Three consequences, each of which had to be decided rather than inherited:

- **No hover chip.** An accent chip with a white glyph is the vocabulary for "this is about
  to happen", and painting one on a control that will refuse the press is the same broken
  promise as a digit badge on a disabled palette row. Hover is still *tracked* for it,
  because the tooltip is the whole reason it is on screen.
- **The click is swallowed, not passed through.** The absent button let its slot fall
  through to the header, which selects the pane and raises a window. That was harmless
  while nothing was drawn there and is not harmless now: answering a press on a dead
  control by raising an unrelated window is worse than answering it with nothing.
- **The middle- and right-click guards over the slots stopped testing visibility.** They
  existed because the last tab's rect can reach the reserved slots once tabs are at their
  minimum width, and they let a press through where no button was drawn. With every slot
  filled there is nothing to let through: a dim button is still a button, and neither the
  action palette nor a tab close may fire from pressing one.

**Dim is the draw fraction, not a third tinted image** — `disabledGlyphFraction`, 0.35 —
and that is a compositing fact rather than a shortcut. `tintedSymbol` fills `sourceAtop`
over an already-black template, so a *translucent tint* blends towards black: it dims a
white glyph in dark mode and does nothing whatsoever in light mode, where `labelColor` is
already black and a disabled glyph would have come out identical to an enabled one.
Dropping the draw fraction instead lets the plate and the wallpaper show through, which
behaves the same way in both appearances.

Measured offscreen against the real view, ink at the glyph's strongest pixel:

| | enabled | disabled | background |
|---|---|---|---|
| dark mode, #202020 wallpaper | 216 | 123 | 32 |
| light mode, #E8E8E8 wallpaper | 1 | 139 | 232 |

Both directions land where a disabled control belongs: plainly dimmer than the three live
buttons beside it, and nowhere near vanishing into the plate — which would put the trailing
slot back to looking like it failed to draw, the exact thing this change was for. The
fraction is a much smaller lever than it looks, because antialiasing compresses everything:
0.25 only moved dark-mode ink to 109.

**The hairline before the group is gone** (2026-07-28), and its 9 pt slot stays as
padding (`buttonGroupGap`). It was added when the tabs ran straight into the buttons and
the right end of a header read as one undifferentiated row; the plate answers that now,
and better, so a line 5 pt from the plate's own edge was a second answer to a question
already answered. Keeping the width is what stops the tabs reflowing over a purely
visual change, and it is still what keeps a tab from touching the plate.

**The buttons were too dim, and this was measured before it was fixed** (2026-07-28).
They were drawn at `secondaryLabelColor` in 11 pt medium while every tab title in the
same header is full `labelColor`, so they were the dimmest ink on the strip — which
reads as *disabled* rather than as quiet, and these four buttons are the only way to
shape a space. Rendering the real `TabBarContentView.draw` offscreen over a plate
sampled from a screenshot of the running app put a number on it: the brightest pixel of
a button reached **174** where the tab label beside it reached **238**. Three changes,
in order of how much each contributed:

- **`labelColor`, not `secondaryLabelColor`** — parity with the text it sits beside.
- **12 pt semibold, up from 11 pt medium.** These glyphs are mostly 1 pt strokes, so at
  the lighter weight most of a stroke was partial coverage and never reached full ink.
  Weight matters more than size here: it is what puts pixels at the nominal colour.
- **A plate behind the group** — `labelColor` at 9%, rounded, covering the four slots.
  A tint of the label colour rather than a fixed grey for the reason the inactive tab
  fill uses one: it lifts in dark mode and darkens in light, and any single colour is
  wrong in one of them. Measured +17 luminance over the bare header in dark mode and
  −16 in light.

Re-measured after: peak ink **229** against the label's 238, with slightly *more*
contrast over its own background than the text has (+112 against +102).

This **reverses an earlier decision** recorded here — that a tinted plate behind the
buttons "draws more attention than a break needs". That was true of a plate doing the
*separator's* job; it is not true of a plate doing this one, which is to say that the
right-hand end of the header is a control surface. The two shipped side by side for one
commit and the hairline then went: the plate makes the break by itself, so a line 5 pt
from its edge was a second answer to a question already answered.

**Hover is an accent chip, and its geometry comes from the plate.** A `labelColor` wash
at 14% was already marginal over a frosted plate on arbitrary wallpaper — the finding
`ColumnDividerView` records — and against the new plate it was barely a change at all.
It is now a `controlAccentColor` fill with a **white** glyph, the vocabulary the active
tab already uses. The chip is grown 2 pt around the glyph and then **clamped to the
plate's height and to its own slot**, and its corner radius comes from its own height:
`tabBarHeight` is a user setting, and at 18 pt a chip grown by a constant stood proud of
the plate, with a fixed 5 pt radius turning it into a circle. Same rule the divider band
follows — anything drawn inside a band is derived from the band's own size.

**The tabs follow that rule too** (2026-12-06). They were a fixed 22 pt, so raising
`tabBarHeight` to 48 grew a tall strip around tabs that stayed put — reported as looking
wrong, and it did. A tab now fills its header less `tabVerticalInset` (3 pt) above and
below, the plate's own inset, so tabs and plate are one height at every setting. The
default went from 28 to **26 pt** the same day (a 20 pt tab), chosen by eye once the tabs
filled the strip. It is a plain default, not a migration: a config that already stores
`tabBarHeight` keeps its value, and only a new config or one missing the key gets 26.
The drop indicator follows
(2 pt proud of the tab at each end, as before). The title stays 11 pt and the icon 14 pt,
centred: the setting is a hit-target size, not a zoom.

The plate covers **all four slots, including a reserved one with no button in it**. That
is the reservation rule again: the group's footprint must not move as `close` comes and
goes, and a plate that resized with it would reintroduce exactly the reflow the reserved
slots exist to prevent.

`refit`'s **tint** comes from `Placement.isManuallySized`, **never from comparing
frames**: Terminal quantises to whole character cells and a stubborn window gets
centred, so a frame comparison would leave the button lit forever on panes that
are already as fitted as they will ever get. (That was the rule for its *visibility*
until 2026-07-28, and it holds unchanged for the thing it now decides.) `close`
visibility is
`ColumnStacks.canClose`, false for the only pane — where the action would do nothing.

**The buttons' tooltips are a panel of our own, because `addToolTip` never showed them**
(2026-07-28). They were registered with it from the day the buttons landed and were never
seen — and the reason is the one `ColumnDividerView` already records for the cursor: we
are an `LSUIElement` agent showing a `.nonactivatingPanel`, so we are never the *active*
application, and AppKit arbitrates tooltip display for the active app exactly as it
arbitrates the cursor. `UI/HeaderTooltipPanel.swift` is one shared panel we place
ourselves, so it does not depend on that arbitration.

Four decisions in it:

- **It never takes a click** (`ignoresMouseEvents`). It appears a few points from the
  button that summoned it, which is where the hand is already going.
- **Below the button, flipping above only if there is no room, then clamped** — a pane
  header is at the *top* of its pane, so below is the pane's own content and above is the
  display edge. Same order as `ActionPalettePanel.positionNearPointer`.
- **0.5 s, shorter than the system's ~1 s.** These are 16 pt glyphs whose whole problem is
  that they need explaining. It is armed only when the hovered button *changes*, which is
  what makes the delay reachable with a moving pointer.
- **`PanelLevel.headerTooltip` is `.floating + 2`** — above the tab bar, since a label
  drawn under the bar it describes would be invisible in the one place it is wanted, and a
  step above the onboarding window rather than tied with it.

Everything dismisses it: leaving the strip, moving to another button, any press, and
`TabBarPanel.hidePanel` — that last one matters because switching to a native space hides
the headers without the pointer moving, which would otherwise leave a label naming a
button that is no longer there. `apply` cancels it too, and drops the hover state, because
`hoveredButton` is an index into the array it has just rebuilt.

The strings say **where the result goes**, not just the verb: `Split horizontally — new
pane below` is the `PaneAxis` trap answered before the click rather than after it, and
`Close this pane, its tabs go to the neighbour` answers "where do my windows go". And the
`refit` tooltip gains `— one has been resized by hand` while it is lit, which is the only
place that accent tint can be explained.

**The tabs keep AppKit's tooltips**, deliberately not converted: a truncated title is
still readable in `--inspect` and in the action palette, so it is not the only place that
information lives, and one unexplained mechanism is enough.

`mouseDown` tests the button rects before the tab rects, because the last tab's rect
can reach them once tabs are at their minimum width.

**Every tab is drawn or behind the overflow button** (2026-12-13). `TabStrip` in `TabPanesCore`
decides both. Tabs shrink from 220 pt to a minimum, and when even those do not fit, a consecutive run
is drawn and a button at either end of it opens a menu of the rest. The minimum is
the user's: *Minimum tab width* in Settings › Layout (`LayoutMetrics.minimumTabWidth`),
60 pt by default, the whole tab with its close button. Its range is 44–220; at the top
tabs never shrink, and a hand-edited value outside it is clamped when drawn.

*What it replaced lost windows.* The row was clipped by testing `x + width <= limit` on a
width computed to fill it exactly, so rounding alone pushed the last tab a hair past the
limit and it was dropped: on a 1728 pt display the newest window had no tab at 13, 14, 15,
21, 22, 24 and 33 tabs, each of which had room for over 100 pt at 13. How many fit is now
counted, and the width follows from the count; the test sweeps 1–60 tabs over hundreds of
widths asserting that drawn plus hidden is always all of them.

*The strip slides, and only as far as the active tab needs.* The order never changes, so
what is drawn is still the order `⌃⌥←/→` walks. Where it is scrolled to is kept per pane in
the view, because it has to survive a redraw: derived from the active tab alone, clicking a
drawn tab would shift the row under the pointer. The test re-lays every strip with each
drawn tab active and asserts nothing moved.

*One button per end, each for the tabs hidden past it*: `«4` at the left, `»3` at the
right, and only where there are any. The first version had a single button at the right for
both, with a separator in its menu; on the last tab it sat beside nothing hidden and listed
tabs that were to the left, which the user found at once. Reaching an end hands its
button's room back to the tabs, so the row can hold one more there than in the middle.

*A button is also that end of the pane as a drop target*: `«` makes a dragged tab the
first, `»` the last, and the button lights up instead of an insertion bar, since the spot
is among the hidden tabs. Between the buttons a drop goes where the bar says, which is why
`TabSlots` takes the index of the first drawn tab.

*The menu is an `NSMenu`*, not the palette: its rows are tabs, not destinations. It logs as
`tab overflow menu:`. One tab always shows, narrower than the minimum if it must be, down
to 44 pt; a header too narrow even for that shows one button for all of them — it used to
say *No windows*.

*At the minimum width a title is cut, not ellipsised*: the ellipsis is as wide as the
letters it replaces, and left some tabs showing nothing else.

**Every tab has a close button.** On by default, switchable off in Settings › Layout
(`Configuration.showTabCloseButtons`), which leaves more of each title showing. It runs
`closeTab` like the other two ways in, and commits on mouse-**up** over the same button, for
the middle-click's reason below. Pressing it neither selects the tab nor starts a drag:
closing a background tab should not raise its window first. Its hover chip is the header
buttons' accent, except on the active tab, where accent on accent would not show.

**The way back to a window with no tab** (2026-12-13). A window that floats — System
Settings, an installer, a dialog — leaves no trace once a pane's window comes forward over
it. The first button of the group opens a menu of the apps that have one.

*One row per app, not per window*: the user asked for that, and it is how the Dock and
Cmd-Tab name things. Choosing one raises every untabbed window it has on this desktop, back to front
so they keep their order; `activate()` alone brings only the main one. The windows are read
when the row is chosen, not when the menu opened, and only from the on-screen list, because
raising one that has moved to another desktop would take the user there.

*Any window in no pane, as long as it is a real one* (`WindowClassifier.isListedAsFloating`):
on the normal layer, standard or dialog, and of a usable size, so a launcher's panel or a
helper window is not a row. It listed only the Always Float apps for an hour. Installer and
System Information float for what they are and were lost the same way, and the user preferred
a dialog too many to one that cannot be found. *In no pane* is asked of the model, not the
classifier: IntelliJ's project window reads as a dialog while one is up, and has its tab.
The known cost is an app like cmux, whose inner panes are dialogs: it is always listed.
Our own windows are not; the status menu opens those.

*A dark accent chip and a count when there are any*, the same signal `refit` gives for a
hand-set size. Both were an accent-coloured **glyph** first, and the user could not make it
out: sampled from a screenshot, the header over their wallpaper was #5F6D84, a mid-tone as
bright as the accent itself, so neither a lighter nor a darker blue had anything to stand
out against. A white glyph on the accent blended 30% towards black measures 6.5:1 whatever
is behind the header, and stays apart from the plain accent of a hovered button.
At the ordinary label colour it was one more white glyph in a row of them, and the user did
not see that it had anything to say. The count is of apps, the rows of the menu, and stops
at `9+`. Its slot is 14 pt wider than the others always, so the tabs do not move as it
changes.

*Disabled when there are none, never hidden*, for the reason `close` is. It is the leftmost
slot so that adding it moved none of the others. Every header on a display shows the same
list, because it belongs to the desktop.

**A tab for a floating window** (2026-12-24). Off by default, Settings › Layout › *Give
floating windows a tab too* (`Configuration.tabFloatingWindows`). Every window the
floating-apps button lists also gets a tab, while the window itself stays where the user put
it: a **floating tab** is an ordinary pane member that `Placement` never frames
(`Placement.unframed`). The button goes on listing it. The tab carries the button's glyph
before the app icon, dropped where a narrow tab has no room for both. It is
orange, the user's choice over white on the button's dark accent chip: the plain label
colour did not stand out. Orange is softer on a light header than on a dark one.

*One gate.* The setting is read in `WindowClassifier.getsFloatingTab`, asked by
`TabController.isTabEligible`, so with it off the model holds no such window. Keeping them
in the model always and hiding them when drawing was considered: the focus walk, the
numbering, the overflow count and the empty-pane test would each have needed the filter.

*To anything asking about the screen, it is still a floating window*
(`TabController.floatingTabs`):

- Moving or resizing it neither detaches it nor marks a hand-set size, and dragging it over
  a pane is not a drop. Its **tab** moves between panes, by drag, keyboard or palette.
- Its tab lives on the display the window is on, and follows it to another. Moving the *tab*
  to another display is refused with a beep: nothing would bring the window along.
- Headers and dividers are not anchored to it, so it draws over them like any dialog.
- `reconcileZOrder` leaves it out. An app can keep a dialog in front of its own window, and
  the pane would otherwise raise that window, and activate its app, on every refresh.
- It still counts as the dialog that holds a blocked window's tab, and is never held itself.
- A pane it joins or leaves takes its active tab from the real window order. Closing a dialog
  would otherwise raise the neighbouring tab over the window it stood on.
- The wake re-home skips it: its frame says nothing about its pane.

New ones join the emptiest pane like any window, under the same *Add newly opened windows*
setting. The top-left pane was the first idea, dropped because one rule is simpler.

*A window that comes back returns to the pane it left* (`ColumnStacks.departed`). This is what
makes switching the setting off and on keep the assignments, and it is deliberately not
limited to that: a window restored from the Dock returns to its pane too, where it used to
join the emptiest. Only `reconcile` remembers; a window the user took out is not put back.
Session-only.

The known cost is the button's: cmux's inner panes are dialogs, so each gets a tab. An app
on the Always Float list gets floating tabs as well.

**Middle-click a tab to close its window.** On by default, switchable off in
Settings › Layout (`Configuration.closeTabOnMiddleClick`). Four decisions worth
keeping:

*It commits on mouse-**up**, over the same tab.* Everything else in
`TabBarContentView` acts on `mouseDown`, and this deliberately does not: the
gesture can destroy unsaved work, so pressing the wheel and then releasing
somewhere else has to call it off. `otherMouseDown` arms `pendingCloseWindowID`,
`otherMouseUp` fires only if the pointer is still inside that same tab's rect, and
`mouseExited` disarms.

*`event.buttonNumber == 2` is required.* `otherMouse*` covers every button past
the first two, so a mouse's thumb back/forward buttons arrive at the same handler
and must not close anything.

*Closing presses `kAXCloseButtonAttribute`, it does not terminate.* That is the
same code path as clicking the red traffic-light dot, so the app runs its own
close handling and a document with unsaved changes still puts up its save sheet —
which the user may cancel. The button's `kAXEnabledAttribute` is checked first: a
disabled close button presses to nothing, and without the check that reads as
success and the fallback below never runs.

*Nothing is removed from `ColumnStacks` optimistically.* Because a close can be
cancelled, the tab stays until the window is really gone — `kAXUIElementDestroyedNotification`
or the safety-net poll drops it within ~100 ms, and `ColumnStacks.remove` already
reveals the right neighbour.

*The fallback is quitting the app, and it counts windows through AX.* A window with
no usable close button can only be got rid of by quitting its application, which is
a much bigger action than the gesture promises, so `TabController.closeTab` confirms
with an `NSAlert` whenever the app holds more than one window (a single-window app
quits without a prompt). The count comes from `AXBridge.windows(ofApplication:)` and
**never** from `WindowRegistry`: the registry is built from the on-screen window list,
which is per-space, so it would report "1 window" for an app holding four more on
other desktops — all of which the quit closes. The alert calls
`NSApp.activate(ignoringOtherApps:)` first, because an `LSUIElement` agent is never
frontmost and an un-activated alert can open behind the app it is asking about, and
it is dispatched off the event so the modal loop does not run inside the panel's own
mouse handling.

### `UI/ColumnDividerPanel.swift`
The draggable band between two adjacent panes — a column boundary or a row one —
and the only way to change a split's fractions.

**One panel per divider, not one per display.** A panel spanning the usable area
would sit above every ordinary window at `PanelLevel.divider`, and whether a click on its
transparent region reaches the window underneath is window-server behaviour not
worth betting the whole desktop on. A panel that *is* the grab band can only ever
intercept clicks in the gap between two panes, which is exactly where nothing
else lives — and `minimumDividerGap` guarantees that gap exists, on either axis.
The panel does grow to the whole usable area for the duration of a drag, so the
ghost line and the pane outlines have somewhere to draw; that is safe, because once
a view has taken a mouse-down every event up to mouse-up goes to it however its
window is resized.

Panels are pooled by count per display, not identified: the set of dividers changes
shape whenever the tree does. Each is handed its `LayoutResult.Divider` on every
`show`, and hands it straight back on commit — which is what lets the commit read
the split's own box, fractions and path off it without re-deriving anything.

**Both axes, and the y flip is the only real difference.** The grip pill lies along
the band, so a row divider's handle is wide and flat; the ghost line runs *across*
the axis being dragged; the cursor is `resizeLeftRight` or `resizeUpDown`. The one
genuine hazard is coordinates: the layout speaks AX (y down, from the primary
display) and the view draws in AppKit local coordinates (y up, from the panel
origin). x is identical in both systems, so a column divider only shifts by the
panel origin; y both shifts **and inverts**, which means the allowed range has to be
re-ordered after conversion rather than mapped end for end. Both conversions live in
one pair of functions on the panel, and the AX range is stored in AX and converted
on each geometry change rather than carried around as local coordinates that then
get shifted by hand.

**Preview, then commit.** A ghost line at the clamped pointer position plus a faint
outline of the two affected panes during the drag; the windows are reframed once, on
release. Firefox needs several 0.35 s staged passes to accept a single frame
(`FrameStrategy.staged`), so it cannot possibly track a pointer, and trying would
leave half the apps mid-sequence.

**Panel ordering.** Collected in `UI/PanelLevel.swift`: tab bars and divider panels
share `NSWindow.Level.floating`, the onboarding window is one step above them at
`.floating + 1`, the drop-zone overlay is above those at `.statusBar`, the action palette
at `.statusBar + 1`, and the restore prompt is above everything at `.statusBar + 2`. The
empty-pane
placeholders are the one exception in the other direction, at `.normal − 1` — see
`UI/EmptyPanePanel.swift` for why the only furniture that names a pane holding *no*
windows is also the only furniture that can afford to sit behind them.

**Onboarding takes a level of its own, and `.floating` would not have done** (added
2026-07-28). It was an ordinary window, so anything of ours drew over it; the fix is a
level, but it has to be *above* the furniture rather than joining it. A tie at
`.floating` is decided by whichever window was ordered front last, and that is one
refresh away — `Furniture.show` calls `orderFront` on every pass. During the real first
run this is invisible, because there is no Accessibility permission and therefore no tab
bars at all; it bites the other way in, since **Setup** stays in the status menu long
after the app is managing windows. It stays *below* the drop zones, the palette and the
restore prompt: those are momentary and each was asked for, while this is a window left
open, and it has no business outranking a drag in progress or the way out of a paused
state.

**Granting access steps it down to `.normal`, and asks macOS for no prompt** (2026-12-06).
*Grant Accessibility Access…* used to call `AXIsProcessTrustedWithOptions` with the prompt
option *and* open the Privacy pane. The prompt's only button opens that same pane, and
being an ordinary window it came up **behind** onboarding — two routes to one switch, one
hidden. Its one useful side effect, putting the app into the list so there is a switch to
turn on, is kept by `AXBridge.registerForTrust()`: the check without the prompt plus one AX
request against another process, which is what TCC records as asking. And the button
lowers onboarding to `.normal` before opening System Settings, so the pane the user must
use next comes up over it; the raised level is restored once access is granted, since it
exists to stay above furniture and without permission there is none.

**macOS 27 renamed the pane.** Under Privacy & Security it is now **Device Control and
Data Access**, not Accessibility (observed 2026-12-06 — it is the title of the pane our
link opens). Onboarding, `--inspect`'s refusal and StackSpike's all name it through
`AccessibilityPane` in `TabPanesCore`, which picks by major version, so macOS 14–26 still read
*Accessibility*. Onboarding's line also became *Turn on … in*, not *Add … under*, since the
app is now in the list before the user gets there.

**macOS 27.3 adds two confirmations, and an update can strand the grant** (observed
2026-12-19, upgrading to 27.3). Turning the switch on now asks *Choose Apps for "TabPanes"
to Control*: **Choose Apps** (a per-app list) or **Override System Protections**. We take
the override: the app arranges every app's windows, including apps launched later, so a
per-app list would leave the rest unmanaged, and keeping it current by hand as apps
come and go is too cumbersome to ask of anyone. Whether AX works at all under *Choose
Apps* was therefore never measured. The override then shows a review of everything the
permission class allows (all data, hidden photos, browsing, control, "read and monitor
everything") ending in **Allow System & App Protection Override**. That list is macOS
describing the class, not what we use: AX window reads and writes plus a listen-only
*mouse* tap.

After the upgrade, the existing entry was still listed and switched on, with nothing in
System Settings to say it no longer worked, while the app correctly reported access
**not granted** (`AXIsProcessTrusted` false, so onboarding came up). A Developer ID
signed, notarized build made no difference. Only removing the entry with − and adding
the app again with + fixed it. Onboarding therefore adds `AccessibilityPane.grantHints` under
the untrusted status: how to answer the two dialogs (27.3 and later only), and the
remove-and-add-again step (every version, since nothing distinguishes a stale entry
from one never turned on). The README's *Installing* section carries the same steps
for the user.

Showing it takes three steps in one order — `orderFrontRegardless`, `NSApp.activate`,
`makeKey` — which is exactly what `ActionPalettePanel.present()` does, for the same two
reasons. An inactive app's `orderFront` is **ignored**, and an `LSUIElement` agent
putting up its first-run window is never the active app yet; and ordering a window front
does not make it key. This window exists to have one button pressed, so leaving key
status to be inferred from activation is not a bet worth taking on the very first thing
the user does.

`.floating` (3) is above every ordinary window but **below the Dock (20) and the menu
bar** — the right place for furniture that decorates the desktop rather than
outranking the system's own chrome. It was `.statusBar` and `.statusBar + 1`, which
put the tab bars over the Dock.

Sharing one level between the tab bar and the divider is safe, and nothing depends on
which of the two is in front: their *clickable* areas are disjoint by construction. A
divider panel is exactly its own gap, and `TabBarContentView.hitTest` declines
everything outside a pane's header, so a click in the break between two headers falls
through to the divider whatever the z-order says. The one place the frames genuinely
overlap is a divider mid-drag, when it grows to the whole usable area — transparent
there, and already holding the mouse.

The drop zones sit **above** the headers deliberately, so they read clearly during a
drag; `DropZoneOverlay` therefore trims `tabBarHeight` off the top of every zone rect,
because a zone drawn across the header of the pane it is naming is the alternative.

**Staying out of Mission Control is `collectionBehavior`, not the level.** The tab
bars were drawn straight across Mission Control's desktop-preview strip. The cause
is in AppKit's own definitions:

| flag | AppKit's description |
|---|---|
| `.stationary` | "Unaffected by exposé. Stays visible and stationary, like desktop window." |
| `.transient` | "Floats in spaces, hidden by exposé." |

The panels were `.stationary`, which is an **explicit opt-out of Exposé** — and
Mission Control is Exposé. They are now `.transient`, which is documented to do
exactly what is wanted. `.canJoinAllSpaces` belongs to the other group (which spaces
a window joins, as opposed to how it participates in spaces and Exposé) and is
unaffected: a transient panel still floats across every space, which is what lets one
panel per display serve them all. At most one of `.managed`, `.transient` and
`.stationary` may be set.

**A wrong turn worth recording.** The first attempt lowered every panel below
`kCGDockWindowLevel` (20) — measured: our panels were at 25/26, Control Center's
status items at 25, the menu bar at 24, the Dock's full-display surface at 20 — on
the theory that outranking Dock-owned surfaces was the problem. **It changed
nothing**, because the flag decides Exposé participation and the level does not. The
levels were reverted, since "we do not strictly need to be above the menu bar" is not
a reason to change working code. The lesson: for anything about Spaces, Exposé or
fullscreen, reach for `collectionBehavior` first and read AppKit's description of the
exact flag — it is unusually explicit, and it would have answered this immediately.

**These are ordinary AppKit events on our own panel.** `DragMonitor` is not involved
and stays listen-only. Nor can the drag be mistaken for a window drag:
`WindowRegistry.window(at:)` only considers layer-0 windows, our panels sit above
that, and a drag is only reported once the candidate's own frame moves, which
cannot happen while our panel holds the press.

The whole band is filled at low alpha, not just the visible grip pill: a wholly
transparent region is not dependably clickable, and the band — not the pill — is the
grab area the user was promised. Hover and cursor tracking use `.activeAlways`, the
same pattern the tab bar already relies on to highlight while another app is
frontmost.

**Found in the first session with the divider on screen.** Two things that both come
back to never being the active application:

- **`cursorUpdate` alone does not change the cursor.** An `LSUIElement` agent showing
  a `.nonactivatingPanel` is never active, and cursor management is arbitrated for the
  *active* app, so `cursorUpdate` and `addCursorRect` fire unreliably and the frontmost
  app re-asserts its own cursor as the pointer moves. The fix is to call
  `NSCursor.resizeLeftRight.set()` directly on every tracked `mouseMoved` — and on
  `mouseDragged`, where the pointer has left the band entirely — then
  `NSCursor.arrow.set()` on exit so a resize arrow is not left over someone else's
  window. `.mouseMoved` is in the tracking options for the cursor, not the highlight.
- **The hover state has to be an accent, not a stronger grey.** The band is a few
  points of translucency over arbitrary wallpaper and window edges; a grey wash subtle
  enough not to read as a rendering bug simply disappears. Lit, the band fills with
  `controlAccentColor` at 30% with a hairline edge, and the grip thickens and goes
  white — legible from the corner of the eye rather than only head-on.

**And the *idle* state was invisible — found in the first session with the tiling
tree.** The unlit band filled with `labelColor` at 0.03, which over a photographic
wallpaper is nothing at all: a boundary only announced itself once the pointer was
already on it. Idle is now 0.12 with the grip at `secondaryLabelColor` rather than
`tertiaryLabelColor`. The lit state is untouched — the *gap* between the two is what
says "this is the one under the pointer", and raising the idle alpha without leaving
that gap intact would have traded one problem for the other.

**A narrow band makes the drawing constants band-relative.** With the floor at 6 pt
the drawable strip is 4 pt after the existing `insetBy(dx: 1, dy: 1)`, so a 4 pt
corner radius draws a lozenge instead of a rounded rule and the grip's 4 pt (lit: 6)
thickness would be a pill with its ends cut off. Both are now derived from the band's
short side — `min(4, side / 2)` for the radius, `min(thickness, side − 2)` for the
grip — which is correct at any gap the user configures rather than at one of them.

### `UI/DropZoneOverlay.swift` + `Platform/EventTap.swift`
- A listen-only `CGEventTap` on `leftMouseDown` / `leftMouseDragged` / `leftMouseUp` (Accessibility permission already covers this), correlated with `kAXWindowMovedNotification`.
- While a tab-eligible window is being dragged, show translucent pane drop zones on the display under the cursor.
- **A zone is its pane less the header.** `show` takes the current `tabBarHeight`
  (pushed in from `TabController`, which owns the `ConfigStore`) and keeps it off the
  top of every zone, so the overlay — which sits above the tab bars, see **Panel
  ordering** — never draws across the header of the pane it is naming.
- Both states are drawn in the accent colour, the highlighted zone at 0.30 fill with a
  3 pt stroke against 0.10 with a 1.5 pt one, rather than a neutral grey for the
  unhighlighted zones. Every zone is a *candidate* target, so tinting them all says
  what the gesture is about; the difference in weight is enough to say which one the
  pointer is over.
- On mouse-up inside a zone: assign the window to that column, push it to the top of that column's stack, and snap it to the column rect.
- The tap must never consume events — always return the event unmodified.

#### Dropping onto another display — fixed 2026-07-27

Reported: dragging a window between columns works on one display, but dragging it
from display 2 onto a column of display 1 does nothing — the window flies back to
the display it came from.

The drop itself was fine; the refresh that followed undid it. Two causes, and
either alone reproduces it:

1. **Membership is keyed per space, and nothing took the window out of its old
   space.** `TabController.assign` only rewrote the target space's `ColumnStacks`,
   so after a cross-display drop both spaces claimed the window and both laid it
   out.
2. **Eligibility is geometric, and the geometry has not caught up at mouse-up.**
   `eligibleWindows` assigns a window to the display holding *most of its frame*
   (`DisplayRegistry.display(for:)`), while the drop target comes from the *pointer*.
   A window dragged by its title bar is typically still mostly on the display it
   came from at the moment it is released, so those two disagree — and the
   `ColumnStacks.reconcile` inside the next refresh, which drops any member not in
   the live list, evicted the window from the space it had just been dropped on.
   The old space, still claiming it, then framed it back into its old column.

On one display the pointer and the frame can never disagree about *which display*,
which is why it only ever showed up across a bezel.

The fix keeps geometry as the general rule and makes the explicit assignment
outrank it for exactly as long as it takes to become true. `assign` now removes the
window from every other space's stacks, and records it in `claimedWindow` — a
single (window, space) claim that `eligibleWindows` honours: a claimed window counts
as belonging to the claiming space and to no other, wherever its frame currently is.
`refresh` releases the claim once the window's frame resolves to the claiming
space's display. Deliberately *not* on a timer or after one pass: the staged
strategy takes several 0.35 s verification passes for Firefox, and any refresh in
the middle of one would see the window still standing on its old display and evict
it again. A new drag of that window, or a detach, drops the claim instead.

Two smaller things the same path needed:

- An explicit drop clears `Placement.manuallySized` for that window. Asking for a
  column is asking for its frame, and while the mark stood `setFrame` skipped the
  window — so its frame would never reach the new column and the claim would never
  settle.
- `assign` re-raises the dropped window after the refresh, for the same reason
  `moveFocusedWindow` does: the column the window left has a new active window, and
  `reconcileZOrder` inside that refresh raises it, taking focus off the window the
  user just dropped.

### `UI/EmptyPanePanel.swift` — a persistent frame in an empty pane

Added 2026-07-28, and verified on the live desktop the same day (checklist 65a). A pane
with no tabs already said so in its **header**
(`TabBarContentView.drawEmptyState`: "No windows, drag some windows into this pane"),
but its **body** was bare wallpaper — so an empty column or row was invisible *as a
pane*: nothing showed how big it was, where its edges were, or that dropping a window
there was a thing you could do. The only time the shape of an empty pane was ever drawn
was mid-drag, by `DropZoneOverlay`.

Every empty pane on a tabbed space now shows a frame in its body, looking exactly like
an **unhighlighted drop zone**: 0.10 accent fill, 1.5 pt accent stroke, 10 pt radius,
6 pt inset, centred `Pane N` / `empty`.

**Not a lookalike — the same code.** `DropZoneView` and its `Zone` are reused as they
are, and `isHighlighted: false` is the whole of what makes the two identical. A
reimplementation is the version that drifts. There is no setting: it is always on for
an empty pane on a tabbed space, so no persisted field and none of the config-migration
hazard.

**It draws `windowFrame`, not the drag zone's trimmed rect.** `DropZoneOverlay` starts
from `Pane.rect` and subtracts `tabBarHeight` because it sits *above* the headers.
`LayoutResult.Pane.windowFrame` is already exactly where a window in that pane would
land — header top spacing, strip and bottom spacing all subtracted by
`LayoutEngine.pane(_:in:input:)` — so the placeholder marks the real target instead of
re-deriving a cruder version of it.

**Below every ordinary window**, at `PanelLevel.emptyPane` (`.normal − 1`) — the one
place our furniture goes behind, and the reason `PanelLevel`'s doc comment no longer
says everything is at `.floating`. An empty pane holds no managed windows, so nothing of
ours is hidden by being behind; and any real window that *does* cross the area — a
floating dialog, a window mid-drag — then draws over the placeholder rather than wearing
an accent tint smeared across it. `ignoresMouseEvents = true`: a click in an empty pane
belongs to whatever is behind it.

**One panel per empty pane, pooled per display** — the `ColumnDividerPanel` rule for the
`ColumnDividerPanel` reason: a panel sized to the union of the empty panes would span the
windows sitting between them. `Furniture.showEmptyPanes` is modelled line for
line on `showDividers`, and follows it to every one of its call sites. Three
things it does differently:

- **It hides for the length of a drag.** `DropZoneOverlay` owns the pane bodies then and
  draws the same fill and the same text, so leaving these up doubles both in exactly the
  panes the user is aiming at. The `guard !isDragging` is *inside* the update, not only
  at the drag boundaries, because AX notifications refresh repeatedly while a window is
  being dragged. `DragCoordinator.windowDragEnded` restores them from its `defer` — after the state cleanup,
  and not left to the refresh, because the "dropped outside any pane" and "no display"
  paths return without one.
- **Emptiness comes from the live model** (`stacks[key]?.windows(inPane:)`), for the
  reason `FurnitureScene.stacks` documents: the cached layout's membership is stale the moment a
  tab is touched.
- **It is deliberately absent from `isCoveredByOurPanels`.** That function's contract is
  "every panel is sized to what it draws", so a frame test answers "is the pointer over
  our furniture"; a pane-sized panel in it would tell `WindowSpaceMover` a whole pane is
  unavailable to grab. Safe because `ignoresMouseEvents` means it can never take a click
  — exactly why `DropZoneOverlay` is absent from that list too.

`paneNumber` is the pane's 1-based index in `layout.panes`, so the badge agrees with
`--inspect`'s P-numbering and with the drop zone's own label. Below ~24 pt in either
axis nothing is drawn: the 6 pt inset inverts on a sliver, and a badge nobody can read is
worse than a bare pane. And `DropZoneView` now skips the label when it does not fit the
zone's width, mirroring `drawEmptyState`'s guard in the header — a 22 pt "Pane 3"
overflows a narrow pane, and a frame that stays up is far more likely to be looked at
than a zone shown for the length of a drag. That change is in shared code, so the drag
overlay gets it too.

Dry Run needs nothing: it gates window framing (`placement.dryRun`), not our own panels.

### `UI/ActionPalettePanel.swift` — a named destination, not a direction

Added 2026-07-28. A floating rounded rect listing every action that needs a destination
*named*, with **two triggers**: `HotkeyAction.showActionPalette` (`⌃⌥⇧⌘T`), and a
**right-click on a tab**.

**It replaced `moveWindowToSpaceLeft`/`Right`, which were removed.** Two things were
wrong with them: a relative move clamps at the ends of the desktop list, so desktop 1 →
4 was three separate ~0.85 s gestures; and the chord was a four-modifier reach with
nothing on screen to say what it would do or where the window would land. The palette is
the trigger those actions should have had — and while it was being built it was cheap to
carry the rest of the status menu's keyboard-worth actions with it.

**Right-clicking a tab opens it for *that* tab** (added 2026-07-28, one commit later).
A tab is a window the user is already pointing at, so this makes the palette a genuine
per-tab menu: send *this* tab to desktop 3, move *this* tab to pane 2, close *this* tab —
without activating it first. Five decisions in it:

- **The subject is the tab that was pressed, not the focused window.** Every row acts on
  it, which is why the window is the accent heading, and nothing else about the panel
  needed to change: `showPalette(display:key:subject:source:)` is one builder with two
  callers, and every row builder already took the subject as a parameter.
- **It does not activate or raise the tab.** Acting on a tab without switching to it is
  the whole point. (A desktop move still raises the window as part of its own gesture,
  because it has to press that window's title bar — unchanged.)
- **The desktop and pane rows come from the right-clicked tab's own display**, not the
  menu-bar display's. Identical on one display, different across two — which is why
  `moveFocusedWindow(toDesktop:carrying:on:)` grew that last parameter: it resolved the
  display from `activeDisplay` and then used it four times (the desktop count, the current
  index, `landedOnDesktop`, and the adoption on arrival), so without it a right-click on
  the second display counted the first display's desktops. The subtitle names the display
  it means, which is what keeps that honest — see *Three notions of "which display"*.
- **A right-click on the bare part of a header does nothing**, matching middle-click,
  which also only arms on a tab. `TabBarContentView.hitTest` already declines everything
  outside a header, so a press in the break between two falls through to the window
  underneath. A right-click on a header *button* does nothing either — the same
  header-button guard `otherMouseDown` makes, for the same reason: the last tab's rect can
  reach the reserved slots once tabs are at their minimum width.
- **Deliberately not an `NSMenu`.** The palette *is* the menu, and a second implementation
  of the same destinations is the thing to avoid.

Same tab again closes it, the way a menu does; a different tab re-shows it there
(`AppDelegate.paletteSubjectID`). `TabController` routes the click up through
`onTabContextMenu` with the panel's `displayUUID` — it owns no panel that is not layout
furniture, and `onMoveFailed` is the existing precedent for handing a UI decision back up.
The log names which trigger opened it (`action palette: tab right-click on #1373 cmux`),
the same habit as the four sources named on a tab switch.

**The window is the heading, the desktop is the context.** The first line is the app and
title every row will act on, in `controlAccentColor` — it is the one thing that has to be
read before choosing, and the palette was first built with it as a grey subtitle under the
display name, which had the emphasis exactly backwards. It **wraps to three lines rather
than truncating**: the panel's width is fixed, and a terminal or an editor puts a whole
path in its title, so the end that identifies the window is the part a truncation would
throw away. Below it, the space named the way the status menu names it
(`MenuBarController.summary(display:key:)`, which **names the display it means**), then a
hint line describing only the keys that actually work.

**It opens at the pointer.** Top-left corner a few points past the cursor, the way a
context menu does, flipping to the other side rather than sliding where it does not fit and
only then clamping, so it is always wholly on one screen. It was centred on the display
first, which on a 49-inch display is a long way from wherever the user was working.

That makes **where it appears** and **what it acts on** two questions with two answers:
drawn at the pointer, acting on the display the *trigger* named — the one owning the menu
bar for the chord, like every other keyboard action, and the header's own display for a
right-clicked tab. Both can diverge from where the panel is drawn, and what stops that
misleading anyone is exactly what stops the status menu's header misleading anyone — it
**names the display it means**. Positioning is AppKit coordinates throughout
(`NSEvent.mouseLocation`, `NSScreen.visibleFrame`); nothing here may come from a `CGEvent`,
which is already AX coordinates.

#### Three regions: rail, list, control strip

**Revised 2026-07-28. The child submenu panel is gone, and so is the single column of
rows.** The panel is now a header, a rail with its list beside it, and a control strip —
496 pt wide, and the shape came out of one question: *where do the actions that have no
list go?*

**Why the child panel had to go.** The numbered groups used to open a
`PaletteSubmenuPanel` beside the palette, and most of that code was spent on the
consequences of it being a second window. The two panels had to **overlap by a few points**
so the pointer crossing between them never landed on bare desktop and lost the hover.
Leaving a row could not close the submenu — only entering a *sibling* row could — or the
diagonal move heading into it would close the thing it was heading for. The submenu
deliberately **could not become key**, so the palette had to dispatch every keystroke on
its behalf. And two frames had to be flipped and clamped against a screen edge instead of
one. None of that was wrong; all of it was machinery in service of a decision. Folding the
list into the panel deletes it rather than tuning it.

It also fixes something the submenu could not: **the destinations are never hidden.** The
first step into any group used to be blind — you opened it to find out what was in it.

**The rail holds only what has a list, and that is the load-bearing rule.** A master/detail
layout assumes every rail entry has a detail; four of ours have none — Layout is a
two-state control, and Close tab, Settings and Quit simply happen. Putting those in the
rail would mean designing an empty detail pane, so `PaletteContent` splits them:
`groups` (each of which *must* have children) and `footer`. An empty detail pane is then
impossible by construction rather than handled.

The strip is also, finally, the right home for Layout. It was the first row of a list of
rows while being the only one that neither highlighted nor opened anything — an anomaly in
a menu, and unremarkable in a strip of controls.

**The strip is drawn above the rail, and the panel never resizes.** Both are about the hand
rather than the eye. The list's length depends on which group is open, so anything drawn
*below* it moves as the pointer merely crosses the rail — a target that shifts while you are
reaching for it is the worst thing a menu can do. So the fixed things come first, and
`split()` reserves the height of the **longest** list (`reservedListHeight`) so the panel's
own frame stops moving as well. It shipped for one commit with the strip at the bottom and
`resizeToContent` growing the panel downward from its top edge: the header stayed put and
everything below it jumped between 349 pt and 249 pt as the pointer crossed three rail
entries. The cost of reserving is empty space under a short list, which is much the better
way round.

**The strip is one line, which cost it a label.** All four items with full labels want about
492 pt of a 450 pt strip, and an over-full `NSStackView` does not wrap — it draws the
segmented control straight over the word "Layout". `Tabbed | Native` names itself, so the
word went and the glyph stayed. Everything that is *pressed* keeps its words: bare icons
would fit, but an icon whose only name is a tooltip is the bet that already failed for the
pane-header buttons. The palette does activate the app and take key status, unlike the tab
bar, so AppKit's tooltips probably *would* work here — "probably" is not what the only name
of a control should rest on.

**The rail label and the list heading are different strings** (`PaletteRow.listTitle`). The
rail is 162 pt and `Send window to desktop` does not fit; the heading has the whole detail
column. That also let the two desktop entries stop sharing wording — **Send window to**
against **Switch desktop**, where they were `Move window to desktop` and `Switch to
desktop`: one word apart, adjacent, and differing in the most important way anything in
this panel differs (whether the window comes along).

**Hover on a rail entry swaps the list**, the way hovering a menu item opens its submenu —
and it is safe here in a way it was not before, because there is no gap and no window edge
between the rail and the list for the pointer to fall through.

**Two levels of highlight, both needed.** The rail entry owning the visible list stays
marked while the keyboard is down in that list, or nothing says which list you are looking
at — but marked *softly* (accent at 20%), because a second full-accent row would claim two
things are about to happen. The same three-level idea the tab bar already uses.

**The keyboard model.** `⇥` cycles rail → list → strip, which is the only way to reach the
strip; the arrows act inside one region (`↑↓` in the rail and the list, `←→` along the
strip); `→` enters the list from the rail and `←` goes back; `↩` activates. The panel opens
focused **on the list**, not the rail, because the fast path is picking a destination.
Digits belong to the list wherever the focus is — only one list is ever on screen, which is
what makes that unambiguous, and it means a digit works without first being in the right
region. The hint line is rebuilt per region and still **derived, never asserted**.

**`⇥` follows reading order** — strip, rail, list — so from the list, where the panel opens,
one press reaches the strip.

**The mode is a button strip, and the Inspector is not there at all.** Tabbed and native
are one question with two answers, so they are one row (`PaletteRow.segments`, an
`NSSegmentedControl`) rather than two rows and a checkmark somewhere on one of them —
shorter, and the current state is read instead of hunted for. Choosing a state dismisses
the palette like any other row: it is a decision, not a settings window left open beside
the work.

**The row around a strip is inert, and that took a second pass.** It was an ordinary row
at first, so hovering it lit the whole width in accent — which says "this is the thing you
are about to press" when the only two things you can press are the segments, and reads as a
bug. So `PaletteRowView.isSelectable` is false for a strip row: no hover fill (the `draw`
guard tests `isSelectable`, so a future caller cannot reintroduce it), skipped by the arrow
keys, and a click on the background around the segments does nothing. It is also the one
row that takes its own clicks, so `hitTest` makes an exception for the control against the
whole-row target. The cost is that the layout is **mouse-only** from the palette, which is
the right trade for two buttons whose state is visible — the keyboard still has the status
menu.

The **Window Inspector was removed** — a debugging window, one click away in the status
menu, and the palette is worth more short than complete. Quit lost its app name for the
same reason the rail labels are short: inside our own strip there is nothing else it could
be quitting, and the long form set the panel's minimum width for no gain.

**The header is icon-led and one line.** The app icon (from `TabController.appIcon`, sharing
the tab bar's cache) identifies the window faster than its name does, and the title is
truncated **in the middle** rather than wrapped to three lines. It wrapped on the argument
that a terminal's title is a path whose *end* identifies it — which is true, and is exactly
why the middle is the part that gives way: head and tail both survive, and the header stops
being the tallest thing in the panel. The subtitle now carries the subject's locator as well
as the space (`… · pane 1, tab 2 of 3`), which is what a right-click most wants confirmed.

The unreachable-desktop reason is **`no shortcut`** with the full sentence in the tooltip.
Spelled out in the row it was the widest thing in the panel — an error message setting the
width of a menu.

**`Close tab`, and the setting tangle behind it.** The palette's counterpart to a
middle-click on a tab, and one of the strip's actions rather than a rail entry: it has no
destination to choose. Its presence is **data-driven** — it appears
whenever `controller.paneLocation(of:)` resolves for the subject *and that space has a
layout*, so it is absent on a native desktop and for a floating window, and present for
the chord too when the focused window is a tab — rather than conditional on which trigger
opened the panel, which is how every other row in here works. The layout half of that test
is not belt and braces: membership deliberately outlives a switch to native mode (only the
layout is cleared), so `paneLocation` alone would offer to close "a tab" on a desktop
showing none — the same reason the inspector gates its box art on the layout rather than on
the stacks.

No digit badge — digits belong to the list, and the strip is not it. It does get **a red
glyph and only a glyph**: a destructive action should read as one before it is hovered, and
tinting the whole item would be a new style for a single row. Its `help` says the
app runs its own close handling and may put up a save sheet that can still be cancelled,
because `closeTab` deliberately leaves the tab in place until the window really goes.

The tangle: `TabController.closeTab` opened with
`guard store.configuration.closeTabOnMiddleClick` — a preference about the *middle-click
gesture*, which would have made this row silently do nothing whenever that setting was off,
the worst kind of dead menu item. The check now lives at that gesture's own call site, the
`panel.onCloseTab` closure in `makeTabPanel`, where it is still read live on every press —
which is what the original comment about not gating at the panel was protecting.

Every row calls an entry point that already existed —
`TabController.moveFocusedWindow(toDesktop:carrying:on:)`,
`SpaceSwitcher.switchToUserSpace`, `TabController.assign`, `setMode`, `closeTab`, and the
very methods `MenuBarController` calls for the rest — so there is one implementation of
each action and not two.

**The keyboard hint is derived, never asserted.** It read `1…9 choose` at first, which was
simply untrue: a display with five desktops offers five digits, one of them is the desktop
already showing, and the root has no digits at all. `refreshHint()` builds it from the
enabled digit rows that were just drawn (contiguous → `2…5`, otherwise the digits listed)
and adds `→ open` only where a group exists. A digit badge is a promise that the key
works, so a disabled row does not get one — and only 1…9 get one at all, since nothing
else can be typed. A disabled row takes no highlight either: an accent fill behind grey
text reads as a row that is about to do something.

Rows come from the **real** desktop and pane counts, never a fixed 1–4, and a row that
cannot work is **disabled with the reason** rather than hidden:

- the desktop already showing ("you are here"),
- nothing to carry ("no window to move"),
- everything that mutates while `controller.isSuspended` — and Quit and Settings stay
  reachable, which is the reason the palette opens at all on a native or fullscreen space,
- a desktop with no "Switch to Desktop N" shortcut is not listed at all any more — see the
  collapsed row below. The shortcuts are read every time the palette is built, so enabling
  one in System Settings makes the desktop appear with no relaunch.

#### One reachability rule, and one row for what it excludes

Revised 2026-07-28, and this is the **third** pass over the same question — the two before
it are kept below because each was right about something.

The rule now: a desktop is listable when it has its own **"Switch to Desktop N" shortcut**,
and *both* lists use it (`DesktopListing`, applied by `PaletteBuilder.desktopList` for both lists). That keystroke is the whole
mechanism at both ends — the palette posts it to switch, `WindowSpaceMover` posts it while
holding a window to send one. The current desktop is always listed as well, with
`you are here`, because that is information rather than a destination.

Everything excluded collapses into **one disabled row that names the desktops**:
`Desktops 6–8 · no shortcut`, with the full explanation in its tooltip, and **absent
entirely** when nothing is excluded. Eight desktops against five shortcuts drew three
consecutive dead rows, each repeating one reason, and they set the panel's height for
nothing. It names the indices rather than saying "3 more desktops" because those are the
numbers the user has to go and bind, and it handles a non-contiguous set (`Desktops 3, 6`)
because shortcuts are theirs to bind and 1, 2, 4, 5 leaves a hole.

What the earlier passes got right, and why each was superseded:

1. **Per-row, not global.** The first version tested `switcher.isAvailable` — "any shortcut
   at all" — so with ⌃1…⌃5 bound it reported *every* desktop live, desktop 6 included. That
   diagnosis stands; the rule is still per desktop, it is just now the same rule in both
   lists.
2. **Stepping is real, so the switch list kept shortcut-less desktops live.**
   `SpaceSwitcher.perform` falls back to "Move left/right a space", one animated transition
   per desktop of distance, and disabling a row for something that works is a genuine loss.
   Also true — and given up deliberately, for two reasons. The two lists then **disagreed
   about whether desktop 6 existed**, which is the first thing a user notices and reads as
   one of them being broken. And a walk to desktop 8 from desktop 2 is six transitions and
   about 2.7 s, which is not what a *named destination in a menu* should mean. Stepping
   remains on `⌃←/→` at one press per desktop, and `SpaceSwitcher.perform` is untouched.

The wording finding from pass two survives intact: the row says `no shortcut` and not
`steps there (2 desktops)`, because the latter described our workaround rather than the
user's problem.

**The status menu no longer lists desktops at all** (2026-12-05). It built `Switch to
Desktop → Desktop 1…count` from the space count alone, which disagreed with the palette's
reachability rule, and on a machine with no "Switch to Desktop N" shortcut its stepped
switch was reported as not landing. Rather than reconcile a second desktop list, it went:
desktops are switched with `⌃←/→` (one press per desktop) or from the palette. Only the
"last desktop switch did not land" warning stays in the menu.

**Dismissal, all three routes.** A selection (the panel hides *first* — see below), a
click anywhere outside, and Escape or `windowDidResignKey`. The outside click is an
`NSEvent.addGlobalMonitorForEvents` monitor: a *global* monitor sees only events destined
for **other** applications, so anything it reports is already outside by construction —
the frame is re-checked as belt and braces, and the monitor is added on show and removed
on hide rather than left installed. Re-firing the chord while it is up toggles it closed.

**It activates the app, deliberately, and it is the only panel that does.** Everything
else here is furniture that must never take focus, and `.nonactivatingPanel` is what
guarantees that — but an app that is not the *active* application receives no key events
at all, so a palette summoned by a keystroke could not answer `1…9`, `↑↓`, `↩` or Escape.
`show` therefore calls `NSApp.activate` exactly as `TextWindowController` already does
for Settings and the Inspector, and `hidePanel` hands activation back with
`NSApp.deactivate`. Safe in both directions: `WindowRegistry.appActivated` ignores our
own pid, so nothing in the tab model moves, and the subject window is resolved *before*
the palette appears, so our taking focus cannot change what a row acts on.
`.nonactivatingPanel` still earns its place — a *click* on a row then does not
re-activate us on top of whatever the action is about to do.

**Two ordering traps, both real:**

- **Hide before performing a desktop move.** `WindowSpaceMover.safeGrabPoint` refuses any
  candidate point covered by one of our own panels (`isCoveredByOurPanels`), and a
  palette centred on the display sits over the title bar of exactly the window about to
  be grabbed. The panel hides first and the row's action defers to the next runloop turn,
  so it is off screen before the hit-test runs.
- **The palette is deliberately absent from `isCoveredByOurPanels`.** It is gone before
  any grab happens, and a large centred panel in that test would take a band out of every
  window's title bar for as long as it *was* up. `DropZoneOverlay` and `EmptyPanePanel`
  are absent for the same family of reason.

And one consequence of activating: **the subject window is passed, never re-resolved.**
`moveFocusedWindow(toDesktop:carrying:on:)` takes the window id the palette already showed,
because between building the rows and running one, *our own panel* has been the frontmost
thing on screen — so resolving from AX focus at that point can pick a different window
than the header named. The pane rows are explicit for the same reason.

`PanelLevel.actionPalette` is `.statusBar + 1`: above the drop zones, because nothing
ordinary may cover something the user summoned, and below `restorePrompt` at
`.statusBar + 2`, because the way out of a stuck state still outranks it. `.transient`
like every other panel here, never `.stationary`, or it draws across Mission Control.

`showFailure(_:)` re-shows the panel with `WindowSpaceMover.Failure.reason` — already a
full sentence — in place of the rows, dismissed the same three ways. That is the point of
it: a refused move used to be a beep and a log line, and the sentence on screen is the
input any further fix needs.

`DragMonitor` needs no change: it is listen-only and only ever acts on layer-0 windows
via `WindowRegistry.window(at:)`, and our panels sit above that — the argument already
recorded for `ColumnDividerPanel`.

**Honest scope.** The palette is a better trigger and the grab point below is a real
widening, but the mechanism is unchanged: still the synthetic hold-switch-release
gesture, still needing the target desktop's Mission Control shortcut, and an app that
refuses to be picked up at all still refuses. What changed is that the refusal now names
itself on screen.

### `Platform/WindowSpaceMover.swift` — carrying a window to another desktop

Added 2026-07-27. **Every private API for this is a silent no-op on macOS 26.**

Measured from a throwaway script against a foreign window (a disposable TextEdit
document, on the display that has more than one desktop), SIP enabled, polling the
per-space on-screen window list for 2.5 s after each call:

| call | result |
|---|---|
| `CGSMoveWindowsToManagedSpace` | `err=0`, window did not move |
| `SLSMoveWindowsToManagedSpace` | `err=0`, window did not move |
| `CGSAddWindowsToSpaces` + `CGSRemoveWindowsFromSpaces` | `err=0` each, window did not move |
| `CGSSpaceAddWindowsAndRemoveFromSpaces` | `err=0`, window did not move |
| `CGSSetWindowTags` (sticky, then switch) | `err=0`, `CGSGetWindowTags` reads back zeroes |

All ten symbols *resolve*; they simply do nothing to a window this process does not
own. That is the `CGSManagedDisplaySetCurrentSpace` lesson in a new place — a success
return from a call that did nothing — and it is why the check here is the per-space
on-screen list plus the desktop index, never a read of anything we wrote. It also
matches the wider evidence: moving another app's window between desktops is only known to
work through a scripting addition, which needs reduced SIP, and this project will not do
that.

Two earlier probe runs looked like *corruption* rather than a no-op — a window
reporting no space at all. Both were bad measurements: one targeted an off-screen
window picked from `.optionAll`, the other aimed at a space belonging to a different
display than the window. Worth recording because the wrong conclusion was reachable
and alarming: **resolve the target space from the window** (`CGSCopySpacesForWindows`,
then the display whose space list contains it), not from "the first display with more
than one desktop".

So the shipped mechanism is a synthetic version of the gesture macOS itself supports:
hold the window, switch desktop while holding it, release. Reuses the desktop chord
`SpaceSwitcher` already reads from `com.apple.symbolichotkeys`, so a desktop with no
number bound is out of reach — accepted, and named in the log and diagnostics when it
happens. (Stepping with "Move a space" would also work, since the window travels for
as long as the button is down, and is worth adding if the limit ever bites.)

**Verified working on the live desktop, 2026-07-27**, in both directions and on both
of a display's columns. Measured end to end at ~1.38 s first, then tuned to ~0.85 s:

| segment | cost | notes |
|---|---|---|
| hotkey → grab | 132 → ~0 ms | the raise and its settle are skipped when the window is already frontmost, which it is whenever the action targets the focused window |
| grab → picked up | 193 → ~90 ms | was 6 steps of 6 pt at 30 ms; every observed pick-up reported *exactly* 36 pt, so the cost was as much the polling latency as the distance. 15 pt steps at 25 ms reach either limit sooner |
| chord → switch observed | ~340 ms | macOS's own transition. Not ours to shorten, and not something to ask the user to turn off — it is absorbed |
| hold after the switch | 300 → 250 ms | the delay that stops the window being dropped mid-transition. The last thing to shorten |
| release → column assign | 350 → 200 ms | verification and the column reframe |

Three findings worth keeping:

1. **A single early check refuses windows that would have come.** The first version
   looked once, 100 ms in, and gave up: only two drag events (~5 pt) had gone out by
   then, which is around the window server's own threshold for starting a window drag,
   and the app's AX position had not caught up either. TextEdit was refused outright.
   The pick-up now keeps dragging and keeps checking for up to 600 ms.

   **And the check is a heuristic, not a gate** (revised 2026-07-28). Measured on cmux,
   which draws its title bar out of an `AXHostingView`: the permissive grab tier accepted
   a point on it, 60 pt of drag produced *no change at all* in the window's AX origin, and
   the gesture was abandoned — while doing the identical thing by hand (press that band,
   hold, press ⌃2) moves the window perfectly. The app simply never reports the move. So
   an unproven hold now **posts the chord anyway** and lets the ground truth decide: the
   desktop index, plus the window appearing in the new desktop's on-screen list. Two
   things make that safe rather than reckless — the press has *already happened* by the
   time the check runs, so abandoning protected nothing and only lost the move; and the
   pointer is put back on the grab point first, exactly as the proven path does, so the
   window never rides the transition offset. The distinction is kept where it is useful:
   the log says `hold not proven … posting anyway`, and an unproven hold that fails to
   deliver reports `pressDidNotTakeHold` rather than the vaguer `didNotLand`.
2. **Release on a timer and the desktop changes without the window.** That was the
   first "working-looking" version — a fixed 0.75 s hold. The hold is now *polled*: it
   waits until the desktop index is observed to have changed, then holds
   `holdAfterSwitch` longer before letting go.
3. **Put the window back before it travels.** Picked up 36 pt to the right, it rode the
   whole transition offset and the layout snapped it back on arrival — three movements
   for one action, and the thing that read as "very jarring". Dragging it back to its
   original point *while still held* costs nothing (the drag session is already
   established; further motion only moves the window) and leaves one visible change:
   the desktop transition itself.

The pointer still flicks to the title bar and back. Hiding it was considered and
rejected: `CGDisplayHideCursor` from a non-active `LSUIElement` agent runs into the
same arbitration problem `NSCursor` does (see the divider notes), and a cursor that
fails to come back is far worse than one that flicks.

Three safeguards, all load-bearing:

1. **The grab point is hit-tested, not guessed.** `AXUIElementCopyElementAtPosition`
   answers what is actually under a candidate point, and the press only happens on an
   inert role (window, static text, image, toolbar) belonging to *this* window and not
   covered by one of our own panels. Whitelist, not blacklist: an unknown role costs a
   refusal, not a mangled window. This matters most in browsers, where the top strip is
   a row of tabs and pressing one tears it out into a new window.
   The **strip just right of the traffic lights is the first candidate** and the
   reliable one: apps that draw their own title bar — Firefox, IntelliJ, Electron
   shells — still leave close/minimize/zoom to the system and still keep that band
   draggable, whereas the middle of the title bar is tabs and the right end is window
   controls. Its geometry comes from those buttons' own AX frames, so the title-bar
   centre line is read rather than assumed.

   **Revised 2026-07-28 — the whitelist everywhere was why this only worked with
   native-style apps.** An app that builds its title bar out of custom views reports
   `AXGroup`, `AXUnknown`, `AXSplitGroup`, `AXLayoutArea` or something app-specific at
   every candidate point along it, so every candidate was refused and the move failed
   with `noSafeGrabPoint` — a beep and nothing else, which is the "only works with
   native-style apps" symptom. The hit-test is now **two-tier**:

   | tier | where | rule |
   |---|---|---|
   | 1 | the traffic-light band (`rightmost + 24`, `+ 56`, `+ 88`) | **deny-list**: accept any role except a known-interactive one (`interactiveRoles` — buttons, tabs, radio groups, text fields and areas, links, sliders, scroll bars, menu items, cells, rows, tables, outlines, lists, web areas) |
   | 2 | `midX`, `midX − width/4`, `maxX − 24`, `minX + 100` | the original strict `inertRoles` whitelist |

   The asymmetry is the whole argument. Those tier-1 candidates are derived from the
   close/minimise/zoom buttons' own AX frames, and **those buttons resolving is the
   evidence that the app left window controls to the system** — which is exactly the
   case where the strip beside them is the system's draggable band. Where no buttons
   resolve, the app draws its own controls too and tier 1 does not exist for that
   window, so this is conservative by construction. Tier 1 is tried first, so the
   permissive rule is the first choice and the strict one the fallback. The documented
   hazard is still covered: browser tabs report `AXRadioButton`/`AXTab` inside an
   `AXRadioGroup`/`AXTabGroup`, all four on the deny-list, so Firefox's first tab
   beginning close to the buttons is still refused.

   **The window-identity check was relaxed in the same change.** A hit element that
   resolved to no window id was refused outright, and a plain `AXGroup` in a custom
   title bar frequently has no `kAXWindowAttribute` at all — the other half of the same
   symptom. A nil window id is now accepted when the hit element's **pid matches** the
   target's (`AXBridge.pid(of:)`): same application, point inside the window's own
   frame, our own panels already excluded above.

   What keeps the permissive tier safe is the deny-list plus the **ground truth at the
   end** — the desktop index *and* the window appearing in the new desktop's on-screen
   list — and the button always coming back up through the one `release` path. It is
   deliberately *not* the pick-up check, which turned out to be a heuristic that some
   apps fail while moving perfectly well (finding 1 below), and which never protected
   anything anyway: by the time it runs, the press has already happened. The log now
   names the **accepted** point's role and subrole as well as each rejection — with a
   permissive tier in play, "which element did we actually press" is the first question
   a misbehaving app raises.
2. **The press is checked for having taken hold** — the window's own AX origin should
   follow the small drag — *before* the chord is posted. Where it does not, the gesture
   continues unproven rather than being abandoned, and the verification above decides;
   finding 1 has the measurement that forced that change.
3. **The release is scheduled when the press is posted**, not on the success path, so
   no early return or failed check can leave a window stuck to the pointer.

`SyntheticInput` marks every event it posts in `eventSourceUserData`, and `DragMonitor`
skips marked events. It is the **only** poster of synthetic input — `SpaceSwitcher`'s
desktop keystrokes go through it too (they had a private unmarked copy until 2026-12-05;
harmless while the tap watched only the mouse, a trap the day anything taps keys). Without that, our own synthetic drag reads as the user dragging a
window: drop zones would appear and mouse-up would be committed as a drop.

**The destination is absolute, not a step** (revised 2026-07-28). `moveFocusedWindow(toDesktop:)`
replaced `moveFocusedWindowToSpace(forward:)` and the palette is how a desktop is chosen —
see `UI/ActionPalettePanel.swift` for why the relative version had to go. An index outside
the desktop list, or the desktop already showing, is **refused rather than clamped**: a
"move" to where the window already is would hold it for the full `switchTimeout` waiting
for a desktop change that can never arrive. **Which display the index counts along** is a
parameter (`on display:`, defaulting to `activeDisplay`) rather than always the menu-bar
display, because a palette opened by right-clicking a tab describes that header's display
and must move the window along the desktops it actually listed.

On arrival the window joins the **same column number** it left. `TabController.assign`
clamps, so a desktop with fewer columns puts it in the last one rather than leaving it
unmanaged, and `assign` is also what removes it from the old desktop's columns. Focus
follows for free: the gesture carries the user along with the window.

Unlike focus and move, this is allowed on a **native** desktop — it needs no column
model at either end. A fullscreen space is refused; its window cannot be dragged.

### `Platform/SpaceSwitcher.swift`

**Revised 2026-07-25 after measurement. The original design below was wrong, and
the "primary" strategy has been removed.**

The plan was a strategy chain: `CGSManagedDisplaySetCurrentSpace` as the instant,
animation-free primary; a re-read to verify; synthetic `Switch to Desktop N`
keystrokes as the fallback. What ships is only the keystroke.

#### Why the CGS write had to go

`CGSManagedDisplaySetCurrentSpace` **does not switch spaces on macOS 26. It
corrupts state.** It writes the CGS "Current Space" field without asking the
window server to perform a transition, so the display keeps compositing the old
space while every CGS reader believes it is on the new one.

Measured on the three-display setup (macOS 26, Darwin 25.5), 5 attempts across
every call ordering including the `CGSShowSpaces` + `CGSHideSpaces` + set
incantation: the CGS field took the new value **every** time; the on-screen window
list — per-space, and this app's ground truth for which space is showing — followed
in **1 of 5**, and that one coincided with an unrelated window appearing. At the
end of the run CGS reported desktop 2 while the screen still showed desktop 1's 18
windows.

Two things made this the worst possible failure mode:

1. **The user is left desynced.** The screen shows one space, CGS believes another,
   and macOS's own switching then refuses to move because it also thinks it is
   already there. Recovery needs Mission Control or a trackpad swipe. This is
   exactly the symptom that was reported: "it sort of switches, the tabs and
   windows don't update, and the standard shortcuts think Space 1 is already
   active."
2. **Verification was self-confirming and hid it.** `verify` compared the CGS
   current-space UUID against the value it had just written into that same field,
   so it passed unconditionally. The app logged `switched to space 2 in 215ms`,
   marked the primary strategy *healthy*, and therefore never once tried the
   strategy that works. A verification that reads back what you wrote is not a
   verification.

`CGSCopyManagedDisplaySpaces` (enumeration) is unaffected and still used;
`CGSManagedDisplaySetCurrentSpace` is no longer resolved at all, so it has left the
Diagnostics symbol list.

#### A second, independent bug in the fallback

`postRelativeKeystroke` hard-coded `⌃←`/`⌃→` for "Move left/right a space". Those
chords are **user-configurable**, and on the machine this was diagnosed on they had
been remapped to `⌃⇧←`/`⌃⇧→` — so the plain-control chord was *disabled*, and
posting it did nothing and reported nothing. Posting a chord you did not read is
posting into a void.

So chords are now read from `com.apple.symbolichotkeys` (`SpaceSwitcher.chord(forHotkeyID:)`),
which also means Diagnostics can print what each one actually is:

```
  desktop shortcuts  enabled for desktop 1, 2, 3, 4
    desktop 1        ⌃1
  move left/right    left ⌃⇧←, right ⌃⇧→
```

#### What ships

1. Resolve the direction to an absolute desktop index from enumeration, beeping at
   the ends of the list rather than wrapping.
2. Post the OS's own **Switch to Desktop N** chord, read from preferences. This is
   the only mechanism that performs a real transition from a normal user process
   with SIP enabled.
3. Verify by polling the current index every 50 ms until it reads the target (2 s cap)
   — now meaningful, because we no longer write the field we read. Focus
   reconciliation runs only if it landed. It looked once, at 0.35 s, until 2026-12-05;
   against a transition measured at ~340 ms that reported late landings as failures
   and marked the strategy unhealthy (item 94).

Coalesce rapid repeats: hold the *target* index, not a queue of steps. Never step
through intermediate spaces — that is precisely what makes Ctrl+← slow and
input-blocking.

#### Reaching any desktop, not just the first few

**"Switch to Desktop N only exists for N ≤ 4" was wrong, and it was my assumption
rather than a measurement.** The symbolic hotkey id is `117 + N` and the sequence
keeps going: on the machine in question id 122 is Switch to Desktop 5, bound to
`⌃5` and enabled. Ids for desktops the user has never bound are simply absent from
preferences, which reads as unavailable — correct, and it starts working the moment
they enable it, with no code change.

Two mechanisms, so an unbound desktop is still reachable:

1. **Direct jump** — the `Switch to Desktop N` chord. One keystroke, one transition,
   whatever the distance. Preferred whenever it exists.
2. **Stepping** — `Move left/right a space`, posted once per desktop of distance.
   No per-desktop binding needed, so this covers desktop 9 or 12 on a machine where
   only 1–5 have numbers. Steps are spaced 0.45 s apart because each one is a real
   animated transition and posting them back-to-back loses some.

Only when *neither* is enabled is a desktop genuinely unreachable, and that is
reported by name in the log, beeped at, and flagged in the status menu and
Diagnostics rather than failing silently.

**Consequences to accept.** The animation is back; the fast path never actually
existed, so every switch carries macOS's own ~340 ms transition and that is simply
the cost of the only mechanism that works. Enabling the Mission Control shortcuts is
load-bearing — without at least one of them switching cannot work at all — and it is
the *only* thing onboarding asks for. Diagnostics lists every chord it found:

```
  direct jumps       1=⌃1  2=⌃2  3=⌃3  4=⌃4  5=⌃5
  step one at a time left ⌃⇧←, right ⌃⇧→
```

### Following macOS window activation
Cmd-Tab and Cmd-` focused the right window, but the tab bar kept highlighting the
one the user had just left. **Root cause: app activation had no observer at all.**
`WindowRegistry.start` registered only `didLaunchApplicationNotification` and
`didTerminateApplicationNotification`. AX focus notifications are per-application,
so switching *between* apps reached the model through nothing whatsoever. Worse,
the model then actively fought the user: the next `refresh` ran `reconcileZOrder`
and raised the column's stale active window back over the one just switched to.

Three changes, no new permission and no new private symbol:

- `WindowRegistry` observes `NSWorkspace.didActivateApplicationNotification`, reads
  that app's `kAXFocusedWindowAttribute` (falling back to `kAXMainWindowAttribute`)
  and routes the id through the existing `onFocusChanged` callback — the same entry
  point tab clicks and AX focus changes already use, so there is one path into the
  model rather than three that can disagree. Our own PID is ignored, so clicking the
  status item or the settings window does not disturb the highlight.
- `kAXMainWindowChangedNotification` joins `kAXFocusedWindowChangedNotification` in
  `applicationNotifications`, handled in the same branch. Some apps send only one or
  the other when cycling their own windows with Cmd-`, and which one differs by
  toolkit.
- `TabController.handleFocusChanged` resolves the space from the **window** rather
  than from `activeKey`, exactly as `activateTab` already does, so activation on a
  second display updates that display's tab bar instead of being dropped. An app
  with no window in any column resolves to nothing and is ignored.

`reconcileZOrder` does not undo a Cmd-Tab, because `handleFocusChanged` promotes the
newly focused window in `ColumnStacks` before any refresh runs: the model and the
screen already agree, so the existing "is it already frontmost among its
column-mates" check makes it a no-op. This is on the manual checklist rather than
assumed.

**The activation path is inside the space quiet period.** Activation notifications
also arrive mid space-transition, and following one then would promote a window
belonging to the space being left — a new route straight back into the bounce
documented under Known risks. `handleFocusChanged` therefore returns early within
`spaceQuietPeriod` of `lastSpaceChange`, like every other path that can cause a
raise.

**…which then loses Cmd-Tab across spaces.** Found in the session after the above
shipped: Cmd-Tab to an app on *another* space switches the space and activates the
app in one gesture, so the activation notification lands squarely inside the quiet
period and is dropped. Focus and the space were right; the tab bar went on
highlighting whichever window was active on that space last time, because nothing
ever re-read focus afterwards.

`adoptFocusAfterSpaceChange` closes it. The settle timer reads
`kAXFocusedWindowAttribute` from the frontmost app once and feeds it to `applyFocus`
— the same model update the notification path uses, split out from
`handleFocusChanged` so the guard can be bypassed here deliberately. This cannot
reopen the bounce: the switch has already happened, and recording an active tab
raises nothing and moves nothing. It runs **before** the settling refresh so
`reconcileZOrder` sees the corrected model and leaves the newly focused window alone
instead of raising the stale one back over it; the stacks it needs are already
seeded by the immediate refresh at the top of `spaceDidChange`.

### Which display an action applies to

Two different questions, previously conflated:

- **Keyboard actions** apply to the display that owns the menu bar
  (`CGSCopyActiveMenuBarDisplayIdentifier`, falling back to the display under the
  pointer). That is the right answer for a keystroke, which carries no location.
- **The status item's menu** applies to the display its own menu bar is on, taken
  from `statusItem.button?.window?.screen`. The pointer fallback is wrong here and
  was actively misleading: on a multi-display setup the menu described whichever
  display the pointer happened to rest on, so switching desktops appeared to do
  nothing until the pointer moved up to the menu bar. The summary and every menu
  action use this one display, so what you see and what you change agree.
- **The status item's icon** answers none of these. It cannot; see below.
- **Clicks on a tab bar** apply to the display that tab bar belongs to, and tab
  activation resolves the space from the *window* rather than from whatever is
  active. Without this, clicking a tab on a second display did nothing at all.

#### The status item's icon — `UI/StatusItemIcon.swift`

**One mark, always, plus paused and an update dot.** The icon says nothing about the current desktop.
Two attempts to make it, both abandoned; the reasoning is here so it is not tried a
third time.

*Attempt 1 — switch on the column count* (`rectangle`, `rectangle.split.2x1`,
`rectangle.split.3x1`). Recursion made it wrong: no single glyph describes a column
split into rows, and the number shown was only the *top level*, so a four-pane desktop
read as two columns.

*Attempt 2 — switch on the mode, native versus tabbed.* This ran into a platform
limit. **macOS mirrors one `NSStatusItem` onto every display's menu bar**: a single
image, drawn identically on all of them. Nothing in the API offers a per-menu-bar
icon, and a second status item would appear on every menu bar too rather than on one.
So with display 1 native and display 2 tabbed, whatever the icon shows is wrong
somewhere — the only question is which desktop it describes, and the answer is always
wrong for the others.

It first described `targetDisplay`, the *menu's* notion
(`statusItem.button?.window?.screen`), which resolves to the menu bar last **clicked**.
That produced the reported behaviour: the icon froze on whichever display had last
been used and asserted that state everywhere, so clicking it on display 2 flipped
*both* menu bars to tabbed and clicking on display 1 flipped both back. Repointing it
at `controller.activeDisplay` — the display owning the menu bar — was the obvious fix
and **did not work on the live desktop either**; the icon still did not follow the
user between a native and a tabbed display. That is an open question, not a solved
one, and `Diagnostics → active menu bar` now prints how `activeDisplay` resolved
precisely so the next person can check whether the identifier changes at all when
focus moves. (`CGSCopyActiveMenuBarDisplayIdentifier` does resolve and does return a
real display; whether its answer *tracks* is untested.)

**The resolution is to stop asking.** The icon identifies the app and nothing more,
which is the one thing it can say truthfully on every menu bar at once. Where the
state of a desktop is wanted, the tooltip and the menu header give it and **name the
display they mean** (`Desktop 1 on LC49G95T — tabbed, 2 columns, 4 panes`), so neither
can mislead the way the icon did.

- **the mark** — a window with a tab strip, the first tab solid.
- **paused** — `pause.rectangle`, which outranks it. Safe to switch on where the mode
  was not, because a suspension is app-wide rather than per desktop: there is no
  display it could be wrong for.
- **the mark with a dot** — a newer release is out (2026-12-24). App-wide too, so safe for
  the same reason; paused outranks it. The image is a template and has no second colour, so
  the dot stands apart by a ring cut out of the frame. 5 pt: at 6 the ring cut into the
  second tab.

The mark is **drawn**, because nothing in SF Symbols says "tab strip with one tab
active": the near misses are a split rectangle (the column count again) or a solid
header bar (which loses the tabs). Both decisions in it came from rendering candidates
and looking at them at true menu-bar size rather than reasoning about them — the same
measure-don't-assume rule the rest of this document runs on:

- **Two tabs, not three.** A third collapses into a dot at 16 pt and the strip stops
  reading as tabs at all.
- **`macwindow`'s exact metrics** — the same 18×14 canvas, stroke weight, corner
  radius and inset margin, taken off a render, which is what keeps it the same size as
  `paused` beside it.

### Sleep, lock and display reconnection

**The failure.** Sleep or lock a laptop with external displays attached and the
displays go away; on unlock they come back one at a time over several seconds,
and macOS spends that whole window moving windows between them as it restores
them. The app reacted to every intermediate state immediately, so the user
unlocked and found their columns scrambled onto whichever display happened to be
up first.

Traced, not assumed. Four separate things had to line up:

- `DisplayRegistry` fired `onChange` for every `didChangeScreenParameters`
  whose geometry differed, with **no debounce**. A wake emits a burst.
- `handleDisplayChange` refreshed **synchronously**, with `allowRaise: true` and
  no settle pass — unlike the structurally identical `spaceDidChange`, which has
  both a quiet period and a 0.45 s second pass.
- The destructive step is `ColumnStacks.reconcile`, which has **no geometry in it
  at all**: it evicts whatever is no longer on a space, then adopts it into
  whichever column has the *fewest windows*. Its `live` list comes from
  `eligibleWindows`, which assigns a window to a space purely by which display
  holds most of its frame — an answer that is wrong for nearly every window
  mid-restore. Then `placement.apply` framed them where the scramble put them.
- **The 2 s `WindowRegistry.safetyNet` poll is a second, independent entry point
  into `refresh`.** Gating only the display path would have been undercut within
  two seconds, which is why **the gate lives in `refresh` itself** and not where
  the display change arrives.

There were also **no sleep, wake or lock observers anywhere in the app** — the
only `addObserver` sites were screen parameters, active space, and app
launch/terminate/activate.

**What ships.** From the moment the machine sleeps, locks, switches session or
its displays start changing, the app touches nothing: no framing, no membership
change, no raising, no persisting. `TabController.suspension` is the state, and
the gate is one `guard` at the top of `refresh`, plus one at every entry point that
mutates *before* reaching it — `focusPane` and `closeTab` included since 2026-12-05,
which had been missed: a header click raised a window and a close button pressed one
while paused. The `SpaceModel` (membership, focus), `layouts` and `restoredSpaces`
are left alone — the pre-sleep membership is
the thing being protected.

`Platform/SleepWakeMonitor.swift` is a dumb translator from notifications to two
signals. **All four notification pairs are needed**, none of them redundant:
closing the lid with external displays attached does not reliably post
`willSleep` (the machine does not sleep, only the built-in display goes), a lock
without a sleep still drops DisplayPort monitors on some docks, and fast user
switching drops them while posting neither of the other three.

Gated with it, because each of these mutates the model *before* it would reach
`refresh`: `activateTab`, the three `DragMonitor` handlers, and —
the one that would otherwise have been missed — `handleUserMovedWindow`, which
calls `detach` directly. While the displays are being restored, every window
macOS moves reads as a window the user dragged out of its column. Both
persistence entry points are gated too, including the one `stop()` uses at quit:
what is already on disk is the pre-sleep membership, which is exactly what should
be there. The three directional keyboard actions return `true` — the existing
idiom for "silent no-op", already used for native and fullscreen spaces — so a
held, auto-repeating chord does not machine-gun the beep.

**Only a change of *set* pauses.** `didChangeScreenParameters` also fires for
resolution, Dock-size and menu-bar changes, and `DisplayRegistry` cannot tell them
apart — it only reports that the geometry differs. No window crosses a display
because of one of those, so pausing for three seconds with the tab bars hidden
would be a visible cost for nothing; they refresh immediately, as they always did.
`handleDisplayChange` compares the set of display UUIDs to decide. Any change
arriving while *already* paused still extends the wait, so a display that comes
back at a different resolution is covered, and a lid-close with externals attached
is covered by `screensDidSleep` regardless.

**Readiness, not a timeout.** A restartable `displaySettleTimer` (3 s, reset by
every display change, following the `spaceSettleTimer` pattern) polls at 1 s
until *all* of: Accessibility granted; at least one display; the screens actually
on (`CGDisplayIsAsleep`, public CoreGraphics — no private symbol, no permission);
not locked and the session active; 3 s since the last display change; and **space
enumeration healthy** — `currentSpace(onDisplay:)` non-nil for every display,
unless `spaces.isDegraded`, since a genuinely degraded system must still resume.
Without that last condition, a wake landing part-way through SkyLight's own
recovery keys every layout on `SpaceRegistry.degradedSpaceUUID` and writes a
bogus config entry that outlives the wake.

There is deliberately **no timeout that force-resumes**. A dock that never comes
back must not be able to cause a scramble on its own, so readiness is the only
gate and the user's override is the only other way out: a paused status icon with
a live elapsed count and **Restore layout now** in its menu, plus
`UI/RestorePromptPanel.swift` after 30 s. That panel is `.transient`, never
`.stationary`, for the reason the tab bars already learned.

**Re-home: nearest corresponding column.** On resume, one pass replaces the blind
reconcile. Every window joins the current space of the display macOS actually put
it on, in the column nearest where it landed, keeping its previous relative tab
order — following macOS in both directions, which is what makes replugging repair
itself without ever dragging a window back to a display that might return later.

`TabPanesCore/Layout/MembershipRehome.swift` is the pure, unit-tested half: a landing
matching a window's existing (key, column) is a **no-op**, so the common case
(everything came back where it was) changes nothing at all, tab order included.
Otherwise the window leaves every other space's stacks and is appended to the
target column, processed in an order that keeps a group arriving from a vanished
display in the order it had. Column indices clamp the way `assign` clamps, and
the result is built through `ColumnStacks(columnCount:stacks:active:)` so
`deduplicate`/`repairActive` enforce the invariants in the one place that owns
them: a column's raised window stays raised if it is still there, and otherwise
its first tab takes over.

`LayoutEngine.nearestColumnIndex(to:in:)` is the geometry, and is deliberately
not `columnIndex(at:in:)`. That one takes the *pointer* during a drag and returns
nil outside the columns' vertical band — right for a drop, wrong here, because
after a wake a window can be sitting at a stale y off the bottom of a display
that came back shorter and still has to land somewhere. Most overlap wins, and
failing any overlap, the nearest column centre.

**The displays go quiet before macOS has finished. Measured on the live desktop,
2026-07-27.** Sleep/wake was clean first time — `suspend (asleep)`, one ignored
refresh for the whole 22.5 s, then `re-homed 6 window(s), 0 changed space`. A
display unplug/replug was not: the app resumed 3.5 s after the last display change
reporting `re-homed 5 window(s), 0 changed space` — every window still exactly
where it had been — and macOS then moved a Zen window to the reconnected display
*afterwards*. The window inventory was still churning 20 s later
(`safety-net resync (10 on screen, 11 tracked)`).

Outside the pause, that late move took the ordinary path and hit the same trap
from the other side: an AX move notification → `handleUserMovedWindow` →
`isDetached` → `detach`, and then `reconcile` adopted the window into the
**emptiest column** of the space it had landed on. Geometry played no part, which
is the exact failure the pause was built to stop.

Waiting 20 s before laying anything out would be far worse than following the late
moves, so the app resumes promptly and keeps a **restore grace period** of
`restoreGracePeriod` (15 s) afterwards, during which:

- every `refresh` re-homes by geometry first, so a window macOS moves late joins
  the column nearest where it landed instead of the emptiest one. `rehome` is
  idempotent — a pass where nothing has moved returns the membership unchanged and
  logs nothing — which is what makes running it on every refresh cheap;
- `handleUserMovedWindow` does not detach. It routes the move through
  `windows.notifyChanged` instead, reusing the existing 0.1 s coalescer because a
  restore arrives as a burst. Nothing is given up: a real drag out is committed by
  `DragCoordinator.windowDragEnded`, and this path only exists as the fallback for when the drag monitor
  missed one.

Raising is *not* suppressed for the whole grace period — only the resume pass runs
with `allowRaise: false`, plus the ordinary 0.4 s quiet period. No bounce has been
observed there, and suppressing it would leave the right tab behind its
column-mates for fifteen seconds. If one shows up, that is the fix; do not add it
on theory.

**Re-verified 2026-07-27 with the grace period in place**: sleep/wake with three
displays, 21.6 s paused, one ignored refresh for the whole of it, and no window on
a display it did not start on. Two incidental confirmations from the same run —
both paths that had only ever been reasoned about:

- **A display can take far longer to enumerate than to attach.** The LC49G95T
  appeared in `displays changed` at 15:23:44 but its space was not enumerated until
  15:24:14 — half a minute later, and 26 s after the resume. Both the settle gate
  and the grace period had long since closed. It caused no harm because the ordinary
  space-change path handles it (`restored 6 window(s) into columns`), which is the
  argument for keeping the gate's scope narrow: it protects the *burst*, and normal
  operation is expected to cope with a straggler.
- **The empty-`uuid` fallback works end to end.** That display's desktop reported no
  UUID, was keyed `space-id-<ManagedSpaceID>`, matched a layout saved under the same
  fallback key in an earlier session, and restored all six windows into their
  columns. Previously this was only known to be needed (two such spaces would
  collide on one key without it), not known to survive a round trip through disk.

**One observability lesson from that run.** Making `rehome` silent when it changed
nothing — right for the grace-period passes, which run on every refresh — removed
the one line saying the resume pass had run at all, so the log went straight from
`resuming after asleep` to `refresh (resumed after asleep)`. The resume pass now
logs its summary unconditionally, including
`N window(s) already where they belong`. "Nothing needed doing" and "it never ran"
must not look the same to whoever is reading the log after a wake went wrong.

Each window that changes space is logged individually
(`#1284 cmux: 37D8832A…/A8DF… column 1 → 6621B47C…/8A8F… column 2`). A count alone
could not answer "why did that window end up over there", which is the one
question this feature gets asked — the incident above took a re-run to pin down
because the log only said `2 changed space`.

**`rehome` re-homes; it does not adopt.** A window in no column at all is skipped
unless `adoptNewWindows` is on, and left to `reconcile`, which is where that
setting is honoured. Otherwise turning it off would be quietly undone by every
wake. A window with an outstanding claim is skipped too, for the same reason
`eligibleWindows` honours one: during the grace period a fresh cross-display drop
is still standing mostly on the display it came from, and re-homing it by geometry
would undo the drop.

**No claim is taken by a re-home**, unlike `assign`. A drop has to be claimed
because the user's intent disagrees with where the window is standing; a landing
*is* where the window is standing, resolved with the very same
`displays.display(for:)` call `eligibleWindows` uses, so the reconcile that follows
already agrees. A claim there would be a no-op at best, and at worst pins a window
to a space its frame will never confirm — `releaseClaimsIfSettled` only ever
releases on agreement, never on a timer.

Two more details on the app side worth keeping. Column geometry depends only on the
visible frame, fractions and column count — never on membership — so every target
rect is computed from an empty `ColumnStacks` *before* any membership decision.
And a space this session has never held in memory takes its saved membership from
disk first (`seedStacks`), because creating its stacks directly would make
`refresh` believe it had already been restored and lose the saved layout.

**`claimedWindow` had to become `claimedWindows: [WindowID: SpaceKey]`** (since
2026-12-05 `SpaceModel.claims`, with `assign`, `detach` and `releaseClaims(where:)` as
the only ways to change it). It held
exactly one window, which is enough for a drop; a wake moves a whole display's
worth at once, and with one slot every window but the last is handed straight
back by the next reconcile. Same release condition as before — per window, when
its frame agrees with its claim, never on a timer, because a staged app needs
several verification passes to get there.

**Stale per-display state on disconnect.** `handleDisplayChange` pruned only
panels. For every key whose display is no longer attached, `layouts[key]`,
`verifyTimers[key]` and `focusedColumn[key]` now go too: a surviving
`layouts[key]` makes `managedStacks` report a vanished space as *managed*, so a
keyboard action silently acts on it, and a surviving verify timer runs
`placement.verifyPending` against a layout for a display that no longer exists.
`stacks` and `restoredSpaces` are kept on purpose — membership is the memory that
puts a replugged display's windows back.

**Out of scope, but the next person will meet it.** If macOS gives a reattached
display's desktops **new** space UUIDs, the `SpaceKey` changes and that space
falls back to `SpaceSettings.default` (native), so its saved layout is
unreachable. Same for a display with no CG UUID, which falls back to the
session-scoped `display-<displayID>`. Both are existing properties of how config
is keyed, not something this change introduces or fixes — do not read a lost
layout there as a bug in the settling gate.

### `Platform/HotkeyManager.swift`
Carbon `RegisterEventHotKey` (lighter and more reliable than a keyboard event tap, and still supported). The actions it dispatches are in **Keyboard shortcuts** below.

### `Persistence/ConfigStore.swift`
JSON under `~/Library/Application Support/TabPanes/`. Stores per-(display UUID, space UUID) mode and pane layout — the tree, its fractions, and each leaf's membership by bundle ID + window title heuristic (best-effort restore) — plus the global app exclusion list and hotkey bindings.

**Reset all settings** (Settings › General, 2026-12-06) is `Configuration.resettingPreferences()`:
a fresh `Configuration` carrying only the old `spaces` and `excludedBundleIDs`. A preference
is what Settings edits — metrics, shortcuts, the four options; each desktop's mode, pane
tree and membership are the user's *arrangement*, and wiping them would scatter every
window on the next refresh, so they are kept. **The Always Float list is kept as well and
has its own reset** — *Restore Defaults…* on its tab, `resettingExclusions()` — because it
is built up app by app, and wanting the spacing back says nothing about wanting to rebuild
it (the user's call, the same day). Built from the initialiser
rather than field by field, so a preference added later is reset without being listed.
Open at login is untouched, being macOS's record and not ours. It asks first (a sheet,
*Reset* marked destructive), then re-registers the hotkeys and **rebuilds the window's
content** rather than writing each control back — the controls hold copies of the values,
and a hand-kept list of them would go stale with the next setting added.

**Schema 3 — the pane tree, and the sharpest instance of the quarantine trap yet.**
`SpaceSettings` had the *synthesised* `Codable` conformance, unlike `Configuration`
and `LayoutMetrics`. Adding `layout` to it would therefore have made **every existing
config fail to decode**, and a failed decode quarantines the file — discarding every
saved per-space layout there is. The field would have destroyed exactly the thing it
was for. So `SpaceSettings` got a lenient `init(from:)` (`decodeIfPresent` +
defaults for every field) **before** the field was added. Its `CodingKeys` are spelled
out, because supplying both `init(from:)` and `encode(to:)` means Swift synthesises
none.

The tree is persisted as `PersistedPane` — a **struct, not an indirect enum**, so
Codable synthesis works and the file stays hand-editable. A leaf has `windows` and no
`axis`; a split has `axis`, `fractions` and `children`. Every field past `id` is
optional.

`migrate` rewrites `columnCount` / `fractions` / `columns` into a single
`.horizontal` split of one leaf per column, preserving fractions and membership, so
an old two-column space comes back as exactly two columns at the widths the user had
dragged. The legacy trio is then cleared and **no longer written** (`encode(to:)`
omits it), so there is one authority for a space's shape rather than two that can
disagree. Verified against the real config on the development machine before
shipping: four spaces, every pane count, membership count and dragged fraction
identical, and identical again after a save/reload.

Two details that are easy to get wrong:

- **`migrate` writes a `layout` only for spaces worth remembering** (tabbed, or with
  saved membership). Giving every entry a tree would make `pruneUnconfigured` never
  forget a desktop the user merely visited, and the file would grow without bound.
- **`pruneUnconfigured` has to read `layout`, not just the legacy `columns`.** A space
  the user split into panes is configured even with nothing in it, and testing only
  the old field would start deleting exactly those.

**Depth is rejected on load, the layout only.** `PersistedPane.paneTree()` returns nil
past `PaneNode.maximumDepth`, and the space falls back to a default shape. That is the
right blast radius: throwing would quarantine the config and take every *other*
space's layout with it.

**Structure is always saved; membership keeps its guard.** `persistMembership` never
used to write an all-empty membership over a good one, because a transient empty
state (an app relaunching) would wipe the saved layout. That guard stays — but it
cannot cover the structure, or a freshly split pane would go unsaved until something
landed in it. So the tree is written every time and an all-empty pass carries the
identities already on disk forward.

**Removing an enum case from a persisted `Codable` is the same class of hazard as
adding a field.** A config naming a dropped `HotkeyAction` fails the whole decode,
and a failed decode quarantines the file — discarding every saved per-space layout.
So: `Configuration` now has an explicit `init(from:)` using `decodeIfPresent` with
a default for **every** field (following `LayoutMetrics.init(from:)`), which closes
the add-a-field trap for `Configuration` itself as well; and `hotkeys` decodes
through a `Lossy` element wrapper that drops an unrecognised binding instead of
taking the file down with it. The wrapper consumes exactly one element whether or
not the inner decode succeeded, which is what keeps the unkeyed container in step.

A **cleared** shortcut is `keyCode == nil` and stays in the file. That is distinct
from *absent*, which means "never configured": `migrate` appends a default for any
`HotkeyAction.allCases` with no entry at all, and leaves a nil `keyCode` alone —
otherwise a shortcut the user turned off would come back on the next launch.

### Opening at login — `Platform/LoginItem.swift`

Added 2026-12-06. A checkbox on a new first Settings tab, **General**, and the same control
(`UI/LoginItemControl`) under *Recommended* in onboarding, defaulting off. It registers the
app itself through `SMAppService.mainApp` (macOS 13+), so it appears in System Settings ›
General › Login Items like any other — no helper bundle, no LaunchAgent plist.

**macOS is the only record of it; the config has no field.** The user can switch it off in
Login Items without us hearing about it, so a stored flag would then disagree with the truth
or — re-applied at launch — overrule the user. Every reader asks `LoginItem.state`, which
asks `SMAppService.mainApp.status`; Settings re-reads it whenever its window becomes key,
which is how a trip to System Settings comes back. Not persisting it also sidesteps the
add-a-field decode hazard entirely. `requiresApproval` reads as *wanted*: the box stays
ticked, the note turns orange, and an **Open Login Items…** button appears.
**This is also what the user switching it off looks like** (measured 2026-12-06): the
toggle in Login Items leaves the item registered and reads back as `requiresApproval`, not
`notRegistered` — so the box stays ticked with the orange note, which is accurate, since
ticking is what is still asked for and only approval is missing. *Removing* the item from
the list with `−` is what reads as unregistered, and the box comes back unticked.
**`.notFound` means "never registered" and reads as off.** It was first mapped to
*unavailable*, which disabled the checkbox permanently on the installed copy: `mainApp`
reports `.notFound` until its first `register()`. A copy that genuinely cannot register
finds out from `register()` throwing, which the control shows.

**Only a copy in `/Applications` or `~/Applications` may register**
(`LoginItemEligibility`, in `TabPanesCore`, tested). `SMAppService.mainApp` registers whichever
bundle calls it, so ticking the box in `dist/` or a debug build would make *that* the copy
macOS launches at login — the same trap `build-app.sh --install` refuses a debug build to
avoid. Anywhere else the checkbox is drawn **disabled with the reason** rather than hidden,
and a bare `.build/debug` executable is refused as not being a bundle at all. Folders are
compared by path component, so `/ApplicationsOld` does not count.

A failed register or unregister is logged (`open at login on FAILED: …`), shown on the
control in orange until the next attempt, and the box snaps back to what macOS reports.
Diagnostics prints the state under `configuration`.

### Distribution — the drag-to-install disk image

Added 2026-12-06. `./scripts/build-app.sh --dmg` builds the release app, then
`scripts/make-dmg.sh` packages it as `dist/TabPanes-<version>.dmg`: the
standard Finder window with the app on the left, an `Applications` link on the right, and
a drawn background (`scripts/make-dmg-background.swift`, 1x and 2x joined by `tiffutil
-cathidpicheck`) with an arrow between them and one line on granting Accessibility. Like
`--install` it **refuses `--debug`** — the image is how the app reaches someone else's
`/Applications`, and the copy there is the one granted Accessibility and opened at login.
The installed bundle keeps the name `TabPanes.app`, which is what `--install`
replaces and what `LoginItemEligibility` checks the folder of.

**No third-party tool.** `hdiutil` makes a writable image, Finder lays out the window over
AppleScript (it is the only supported writer of the `.DS_Store` that holds icon positions,
background and view options), and the result is converted to read-only LZFSE (`ULFO`). The
first run asks for the terminal to control Finder; refused, the script stops rather than
shipping an image that opens as a plain file list, since it waits for `.DS_Store` to appear.
Two measured details: **Finder deletes `.VolumeIcon.icns` and clears the volume's
custom-icon flag when it opens the volume** (macOS 27), and `hdiutil create -srcfolder`
drops that file too — so the volume icon is set *after* Finder has written the layout. And
on macOS 27 `hdiutil attach`/`detach` warn that they are deprecated, so `diskutil image
attach` / `diskutil eject` are used where present.

**Signed with the Developer ID when there is one, notarized on request** (2026-12-10).
`SIGN_IDENTITY` unset picks the first *Developer ID Application* identity in the keychain —
by SHA-1, since a renewed certificate shares its name with the expired one until that is
deleted, and `codesign` refuses an ambiguous name — and falls back to ad-hoc only when
there is none; `-` forces ad-hoc. A real identity signs with `--options runtime` and a
secure timestamp (debug builds skip the timestamp, a network round trip), and the build
ends in `codesign --verify --strict`, whose errors are no longer sent to `/dev/null`.
**The hardened runtime needs no entitlements here:** the private symbols are `dlsym`'d
from system frameworks already loaded, which library validation does not govern, and AX,
the event tap and synthetic events answer to the Accessibility grant. Checked by running
`--diagnostics` from the signed release bundle — output identical to the unsigned debug
binary. A side benefit: the designated requirement becomes *team id + bundle id*, which
is stable across rebuilds, so the Accessibility grant survives them — the problem a
self-signed certificate used to be recommended for.

`--notarize` (implies `--dmg`) submits the **image**, not the app: one submission covers
the app inside, and the same submission registers the app's cdhash, so the ticket is
stapled to both the image and `dist/`'s app (the one `--install` copies). On rejection it
prints `notarytool log`, the only place Apple says what it objected to. Credentials are a
notarytool keychain profile (`NOTARY_PROFILE`, default `passwords-notary`), checked
*before* building, since a submission takes minutes. Verified end to end on 2026-12-10:
the first submission was **Accepted** with no entitlements and no changes, both staples
validated, and `spctl` reports `Notarized Developer ID` for the app and the image. Apple's
queue took over ten minutes that day, so "a few minutes" is the usual case, not a bound.

### License — `LICENSE`

TabPanes is free software under the **GNU GPL v3** (2026-12-19). It replaced a paid license
with an online key check. The only network request is the update check below. There is no agreement to accept, no reminder and no license state —
`AppDelegate.applicationDidFinishLaunching` registers the shortcuts and starts managing (or
shows setup, without Accessibility) straight away. `build-app.sh` copies `LICENSE` into the
bundle's `Resources`, since the GPL travels with every copy of the binary, and the
`Info.plist` copyright line says the same in one sentence.

### Update check — `Platform/UpdateChecker.swift`

Added 2026-12-24. At launch, every 24 hours and whenever the setting is
turned on, one `GET` of
`api.github.com/repos/DW8Reaper/tab-panes/releases/latest`, and a notice if its tag is a
higher number than the running version (`ReleaseVersion`, compared numerically). The notice
is a dot on the status icon, a line in its tooltip and *Update available: N…* at the top of
the menu, which opens the release page. **It never downloads or installs anything.**

- **No authentication.** The endpoint is public. Unauthenticated calls are limited to 60 an
  hour *per IP address* (measured), so users do not share a limit; a busy shared address
  can still get a 403, which waits for the next day's check.
- **Pre-releases are ignored**, by GitHub: `releases/latest` skips them, and is a **404 when
  nothing else is published**. That was the case on the day this was written, with 0.3.0
  marked as a pre-release. A 404 therefore means "no full release", not an error.
- **Daily as well as at launch**, because an app opened at login runs for weeks. The request
  waits for connectivity, up to an hour, since at login we are usually ahead of the Wi-Fi.
- **What is sent** is the bare name `TabPanes` as the User-Agent, which GitHub requires.
  URLSession's defaults would name the app version, the macOS version and the user's
  languages, so `User-Agent` and `Accept-Language` are both set. The session is ephemeral.
  Checked against a local server that printed the headers.
- **The address opened is ours**, `AppLinks.latestRelease`, never one from the reply.
- **On by default** (`Configuration.checkForUpdates`), with a checkbox in Settings › General.
  Turning it off cancels a request in flight and removes the notice. *Reset All Settings*
  keeps the choice: a reset must not put someone who opted out back on the network.
- **Failures are quiet**: the log and Diagnostics' `update check` line. A failure keeps an
  update already found. An unbundled build has no version and never checks.

## Keyboard shortcuts

### Seven actions: six on two axes, and a palette

The original set was nine action kinds and **26 registered chords**:
switch-to-desktop-1…9, focus-column-1…3, move-window-to-column-1…3,
set-column-count-1…3, toggle native/tabbed, and per-column tab cycling. None of it
earned its keystroke.

- The **numbered** variants require knowing an index before you press anything.
  Nobody thinks "column 2"; they think "over there". And with 1–3 columns the
  numbered focus and move actions are a worse spelling of a direction.
- **Per-column tab cycling is the wrong unit.** The thought is "the next window
  along", not "the next tab inside this column" — a distinction that only exists
  because we happen to implement the row as columns of stacks.
- Toggle-mode and set-column-count are shape changes made once and then left
  alone. They live in the status menu, where a rarely-used setting belongs.

What replaced them are six actions on the two axes the user actually moves along, plus
the palette — which is where everything *numbered* eventually came back, named on
screen rather than remembered as an index:

| | |
|---|---|
| **Desktop left / right** | The next Mission Control space in that direction on the current active display. `SpaceSwitcher.switchRelative(±1)` — macOS's own shortcut; the CGS write named here originally has been removed, see below. |
| **Focus left / right** | Move focus one window along the flat order below. |
| **Move window left / right** | The same order, but carrying the window, which stays focused. |
| **Show the action palette** | Every desktop, every pane, and the status menu's own actions, each one named, for whatever window is focused. Added 2026-07-28 — see `UI/ActionPalettePanel.swift`, which also has a second, mouse-only trigger: right-clicking a tab opens the same palette for *that* tab. |

**Move window to desktop left / right** existed between 2026-07-27 and 2026-07-28 and
has been **removed**: it could only step one desktop and clamped at the ends, so
desktop 1 → 4 was three separate ~0.85 s gestures on a four-modifier chord that said
nothing about where the window would land. The palette does that job absolutely.
Retiring the two enum cases needed **no schema bump** — `Lossy` drops an unrecognised
binding without quarantining the file, and the unconditional pass at the end of
`migrate` gives `showActionPalette` its default in every config that already exists.
Verified against the real config, which names both retired actions: it loads with no
warning, keeps every space's layout, and comes back with seven bindings.

The default chords are one ladder on the arrow keys, a modifier per rung as the
action does more: `⌃` desktop, `⌃⌥` focus, `⌃⌥⇧` move, and `⌃⌥⇧⌘T` the palette — the
top rung the retired desktop-move occupied, but on a letter, because a palette has no
direction. `⌃←/→` is macOS's factory chord for switching spaces, taken on purpose —
where the user still has it enabled there, ours is not registered at all, because the
action's own job is to post that chord and owning it would re-trigger us.

**Re-cutting a default needs a schema bump.** The old chords are written out in every
config that already exists, so changing `HotkeyBinding.defaults` alone reaches nobody
who has run the app. `ConfigStore.migrate` rewrites a binding only where it still
matches that action's `supersededDefaults` entry *and* carries no `keyLabel` — only
recording sets one, so its absence is the difference between "never chosen by hand"
and "the user picked this". Applied in a single pass from a snapshot of the old table:
two of the new chords are other actions' old ones (`⌃⌥⇧←` was desktop-left and is now
move-left), and applying them one at a time would cascade one action's chord onto
another.

"The current active display" is the display owning the menu bar — the first of the
three notions in **Which display an action applies to**, and the right one for a
keystroke, which carries no location. All six are scoped to `activeKey`, and so is the
palette **when the chord opens it**: drawn at the pointer wherever that is, but acting on
that display, which is why it names that display's desktop in its header. Right-clicking
a tab is the second notion instead — the display that panel belongs to — and the header
names *that* one, so the two cases cannot be confused on screen.

### The flat tab order

`ColumnStacks.allWindows`: every window, in pane order across every pane. From
pane 2 tab 2, one step left is pane 2 tab 1; one step left again is pane 1's
**last** tab. Pane boundaries are not walls.

**Pane order is the in-order walk of the tree's leaves** — depth first, children in
order — which reads as left-to-right then top-to-bottom. A column split into rows is
visited top row then bottom row before the next column starts. Recursion therefore
cost this nothing: the documented meaning of "one flat left-to-right order over every
tab" survived by construction.

`adjacentWindow(to:forward:)` returns the window one step along, and
`shift(_:forward:)` moves a window one step along. They differ in one respect that
matters: **at a pane boundary `shift` steps to the next leaf even when
that leaf is empty.** Focus has nothing to visit in an empty pane, so
`adjacentWindow` skips it — but dropping a window into an empty pane is exactly
how the user fills it, so refusing would be a real limitation. Moving right off the
end of pane *n* makes the window the first tab of pane *n+1*; left off the
start makes it the last tab of *n−1*. `shift` also promotes the window in its new
pane, so it stays the active tab.

Both live in `TabPanesCore`, so the whole traversal is unit-tested without a desktop.

### Off the end of a display, onto the next

Added 2026-12-06. The order used to end at the display's edge. Now, once
`adjacentWindow` or `shift` runs out, both actions carry on into the **display beside
the active one in that direction**, in the arrangement System Settings › Displays
records, which is exactly what the displays' global frames say.

- **Which display.** `DisplayNeighbours.adjacent` (`TabPanesCore`, tested): any display whose
  centre lies further in the direction of travel counts, level, offset or diagonal, and the
  **nearest by centre distance** wins. Requiring a shared vertical edge was considered and
  rejected: a laptop tucked below-right of an external display would then be unreachable
  from the keyboard, and there is no other key for "that one". A display straight above
  or below is on neither side.
- **Where it lands.** The near end of that display's flat order, one level up from how
  `shift` crosses a pane boundary: going right, the **first pane's front** (`slot 0`); going
  left, the **last pane's back**. `ColumnStacks.entryPane` / `entryWindow` state that once;
  the pane is entered even when empty, focus skips to the first window there is. Flat order
  rather than the pane geometrically nearest the edge, by choice: with rows that can skip
  the row the window was in, but it is the walk the shortcuts already document.
- **How it moves.** `TabController.assign`, the cross-display drop's own path, so the
  window leaves the source space's panes and is **claimed** for the target until its frame
  arrives — the same reason a drop across a bezel needed a claim. Focus uses
  `activateTab`, which resolves the space from the window.
- **Where it stops.** A native or fullscreen desktop on the neighbouring display **stops**
  the walk with a beep, rather than being skipped or receiving an unmanaged window. So does
  a neighbour with no tabs, for focus only. Each says why in the log (`… is at the right end
  of the tab order, and <display> to the right shows a native desktop`).

Next press acts on the new display without further work: the raise moves key focus there,
and the menu bar — `activeDisplay` — follows it.

### Stop, and beep

Nothing wraps. Desktop switching already clamped — wrapping past the last desktop
is disorienting and the OS does not do it either — and the flat order clamps to
match — once the displays run out too (see above). `adjacentWindow` and `shift` return
nil/false at a display's ends, the controller then tries the neighbouring display, and
only when that is refused does the caller beep through `EdgeFeedback`, because a silent no-op reads as a **dropped
keystroke**, which is worse than either wrapping or beeping.

`SpaceSwitcher.switchRelative` detects the out-of-range step *before* clamping. It
has to: clamping alone enqueues the desktop we are already on, and `perform` then
returns early in silence. The beep is rate-limited to one per 0.4 s, because Carbon
hotkeys auto-repeat while held and an unthrottled beep on key-repeat is unbearable.

The one place that stays silent is a **native or fullscreen** space: focus and move
do not apply there at all, and a beep on every press would be noise rather than
information. `TabController.managedStacks` tests `layouts[key]` rather than
`stacks[key]`, because column membership deliberately outlives a switch to native
mode — `refresh` clearing the layout is the authority on which spaces we leave
alone, so this stays in step with that decision instead of re-deriving it.

### Defaults, and remapping

| Chord | Action |
|---|---|
| `⌃⌥←` / `⌃⌥→` | Focus left / right |
| `⌃⌥⇧←` / `⌃⌥⇧→` | Desktop left / right |
| `⌃⌥⌘←` / `⌃⌥⌘→` | Move window left / right |

Focus is the most-pressed of the three pairs, so it gets the shortest chord and
the other two add one modifier each. `⌃⌥` remains the base because macOS itself
uses `⌃←/→` for spaces, so `⌃⌥` reads as "the same idea, but ours".

Every one is remappable in Settings → Keyboard, which used to be a **read-only
text view** telling the user to hand-edit `config.json` and relaunch. Each row is
a `HotkeyRecorderButton`: click, type a chord, Escape to cancel, Delete to clear.

- **Key labels come from the recording event** (`charactersIgnoringModifiers`), so
  they are right on a non-US layout. The static table in `KeyCode` stays as the
  fallback for the built-in defaults and for keys that have no character (arrows,
  F-keys, Return) — `TabPanesCore` is Carbon-free and cannot ask the current layout what
  key 12 produces.
- **A chord with no modifier is allowed, and warned about** (revised 2026-07-28). It
  used to be rejected outright, because a Carbon global hotkey *consumes* the
  keystroke: bind a bare `T` and the letter stops reaching every app on the machine
  until it is unbound. That cost is real but it is the user's to weigh — F13 and the
  navigation keys are exactly what a bare binding is for, and one blanket refusal
  blocked those too. So it is **stated, not enforced**: the row carries
  `no modifier — this key is taken from every app` in orange for as long as the
  binding stands (`refreshHotkeyRows`, not just at the moment of recording, because
  the consequence outlives the keystroke), and **Clear** is always the way back —
  reachable with the mouse alone, from a status menu no binding can take away.
  **Return, Enter and Space are the exception and stay refused bare**
  (`neverBareKeyCodes`): those are how you confirm and how you type a gap in every
  app, so taking one globally does not cost a character, it costs the ability to work
  the machine — including reaching the Settings window that would undo it. With any
  modifier they are ordinary chords. Escape and Delete cannot be recorded at all,
  which is the recorder's own doing: it spends them on cancel and clear.
- **A chord already bound to another of our actions is rejected, naming it.**
  `RegisterEventHotKey` would reject the duplicate anyway; better to say which
  action has it than to create a conflict silently.
- A binding that macOS refuses lands in `HotkeyManager.conflicts` and the row says
  "in use by another app". That list already existed and is already in Diagnostics.

### Two traps this cost

**Global hotkeys must be suspended while recording one.** Carbon hotkeys are
dispatched by the window server ahead of the key event, so while ours are live,
recording `⌃⌥←` fires *focus left* instead of reaching the recorder — no view,
first responder or `performKeyEquivalent` override can see a keystroke we already
own. `HotkeyManager.suspend()`/`resume()` bracket recording, wired through
`SettingsWindowController.onRecordingChanged`. (`performKeyEquivalent` is still
overridden, for a different reason: the window runs its key-equivalent pass over
the whole view tree *before* the first responder is offered `keyDown`, so any other
control that claims the chord — a menu key equivalent, the default button, one of
the Clear buttons — takes it and the recorder never sees the keystroke.)

**`moveFocusedWindow` must re-raise the moved window after the refresh.** Crossing
a column changes the window's frame, so a full `refresh` is needed — but the
vacated column now has a new active window, and `reconcileZOrder` inside that
refresh raises it, which activates its app and takes focus off the window the user
just moved. `placement.raise(moved)` afterwards is not redundant; it is what makes
"the window stays focused" true.

## Milestones

0. **Spec committed** — `specs/tab-panes.md` in git. ✅
1. **Phase 0 spike** — validate stacking with IntelliJ + Firefox. Gate on this. ✅ **PASS, gate closed.** IntelliJ + Firefox: 0 failures, 28.3 ms median, Firefox fully occluded throughout. IntelliJ + IntelliJ (mutual full occlusion, both at the exact rect): 0 failures, 22.3 ms median, no drift, no blank frames.
2. **Skeleton** — agent app, Accessibility onboarding, menu-bar UI, `SkyLightBridge` with graceful degradation. ✅
3. **Read-only model** — space + window registry, classifier, debug inspector window showing live state. No mutation yet. ✅ (also available headlessly via `--inspect`)
4. **Space switching + hotkeys** — the standalone win; usable on its own even before tabbing exists. ✅
5. **Layout engine + placement** — columns, framing, stacking, per-space mode toggle. Multi-display. ✅
6. **Tab bars** — panels, tab strips, click-to-raise, live updates from AX notifications. ✅
7. **Drag-to-column** — event tap, drop zones, snapping. ✅
8. **Exclusions + persistence + settings UI** — floating rules, per-app exclusion list, config restore on relaunch. ✅
9. **Hardening** — fullscreen spaces, display hot-plug, app quit/relaunch, per-app quirks found in Phase 0. ✅ — the four quirks Phase 0 surfaced (Terminal quantising, Firefox applying resizes asynchronously, cmux exposing panes as dialogs, window id 0) are all handled; see Known per-app quirks. `Placement` also records any window that would not take its frame, and Diagnostics lists them, so future quirks are discovered rather than guessed.

**First real session (milestones 5–8 running against the live desktop).** Tabbed
layout worked for every app except Firefox, which filled only half its column
vertically — diagnosed above and fixed by the staged strategy, **confirmed working
in the second session**. Space switching bounced back to the previous space every
time; two causes found and fixed (see Known risks), not yet re-tested.

**Second session.** Firefox frames correctly. Remaining issue found and fixed: the
active-tab highlight never moved when a tab was clicked, because the tab bar read
"which window is active" from the cached layout rather than from the live column
model. Fixed along with a related gap — moving focus to a column whose active
window was already active updated no state at all, so the focused column never
changed either. Highlighting now has three levels so an unfocused column still
shows its own active tab, dimmed.

**What has and has not been verified.** The pure core is covered by 112 unit tests
(`swift test`). Private-symbol resolution, space enumeration and display
enumeration are verified via `--diagnostics`. Stacking, framing and raising are
verified against real apps by the Phase 0 spike. Tabbed layout, tab bars and
drag-to-pane have been exercised in a real session. Still unverified: the staged
Firefox strategy, fullscreen spaces and idle CPU. Verified since: the space-switch
fixes, the cross-display drop, carrying a window to another desktop, sleep/wake and
display replug on three displays, the tiling tree itself on 2026-07-27, the day it landed
— header buttons, nested splits and dividers on both axes — and the disabled `close`
button on 2026-07-29, also the day it landed.

## Verification

**Unit tests** (`swift test`) — `LayoutEngine` is pure: pane geometry for a flat row of 1–4 columns *and* for nested trees, fraction changes on both axes, per-leaf tab-bar insets, multi-display frames. `PaneNode` structure: the two insert shapes, per-axis caps, the depth cap, the close rule and parent collapse. `ColumnStacks` invariants and the flat order across nesting. `WindowClassifier` against recorded subrole/layer fixtures. `ConfigStore` round-trip and schema migration, including a config written **before** `layout` existed.

The ported `ColumnStacksTests`, `LayoutEngineTests` and `MembershipRehomeTests` are all written against a **single-level horizontal tree**, deliberately: reproducing today's expectations exactly is the proof that re-keying by `PaneID` and tiling recursively changed no behaviour.

**Instrumented manual testing** — the app manipulates the whole desktop, so the critical paths are inherently manual. Build a `--dry-run` mode that logs every intended AX mutation without applying it, plus a debug inspector showing the live space/window/pane model.

#### The Window Inspector, and why it draws the tree

`inspectorText()` backs both the live Window Inspector and the `--inspect` CLI dump,
so anything added to it is available in a log paste as well as on screen. Three parts,
each answering a question the others cannot:

1. **Per display**: the space, the mode, the one-line `tree` summary, then the box art
   (below), then every pane with its rect, the frame its windows share, and its tabs
   numbered. The display owning the menu bar is marked `(menu bar)` in its heading,
   because that is the one a keyboard action targets and there is no longer a single
   diagram to imply it.
2. **The box art** — one diagram per display, each of that display's **current**
   Mission Control space. It sits inside the display's own section rather than once at
   the end: with two or three displays, "what is that other screen doing" is the
   question, and a lone diagram could only ever answer it for one of them. The current
   space is the only one a display can be drawn truthfully for anyway —
   `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` is per space, so the tab labels of
   any other desktop would be guesses. Reading
   `[1:37% | [2:46% | [3:50% / 4:50%]:53%]:62%]` and picturing it is work; seeing four
   boxes is not:

   ```
   ┌──────────────────────────────────┬─────────────────────────┬───────────────────────────────┐
   │ P1                               │ P2                      │ P3                            │
   │ 1 tab                            │ 2 tabs                  │ 2 tabs                        │
   │ ▶ Zen                            │ ▶ cmux                  │ ▶ Brave Browser Beta          │
   │                                  │                         │                               │
   │                                  │                         ├───────────────────────────────┤
   │                                  │                         │ P4                            │
   │                                  │                         │ 1 tab                         │
   │                                  │                         │ ▶ Brave Browser               │
   │                                  │                         │                               │
   └──────────────────────────────────┴─────────────────────────┴───────────────────────────────┘
   ```

   `PaneDiagram.leafPaddingRows` is the blank row under each pane's labels: without it
   a box is exactly as tall as its text and reads as a boxed *line* rather than as a
   pane, which is the one thing the diagram exists to convey.

   It is drawn only where there is a **layout**, not merely stacks: membership
   deliberately outlives a switch to native mode (`refresh` is what clears the layout),
   so a space with panes in the model and no layout is one the app is leaving alone, and
   drawing its old shape would be a lie. Those say
   `layout           native or fullscreen — no panes here`.

3. **The window list**, where every tab-eligible window now says where it actually
   is: `tabbable — P3 tab 1/2`, or `tabbable — in no pane yet` for one the model has
   not adopted. A window in a pane on *another* display is suffixed with that
   display's name, so the common case stays short.

`P1`…`Pn` number the panes in reading order, and that one numbering is used
everywhere — the diagram, the `pane N` sections, the `P3 tab 1/2` locators and the
`pane N of M` log lines. Correlating three views of the same layout was the whole
reason for it.

**These windows are snapshots, not live views** (`UI/TextWindowController.swift`, revised
2026-07-28). Both re-sampled once a second and replaced the whole string, which re-lays out
a few thousand lines: it flashed, moved the scroller and dropped a selection halfway
through being dragged — the window was worst at the one thing it exists for, copying text
into a bug report. Pausing the timer on the first scroll was tried next and behaved badly
in practice, because whether an update was about to land became something the user had to
keep track of. So the text simply **holds still**, and the bar has **Refresh** (⌘R) and
**Copy all** with a `Snapshot taken 14:12:05` label so a stale number is never read as a
live one. Nothing is missed by waiting: the log the text is drawn from keeps accumulating
regardless.

**Lay out before restoring the scroll, or the tail of the text goes missing.** This was a
real bug in the first version of Refresh: the scrollbar jumped up slightly and the last
dozen or so lines were not drawn until something else forced layout. A text view lays out
lazily, so immediately after the write its frame is still the *old* text's height —
scrolling to the previous origin then clamps against that stale height, and
`reflectScrolledClipView` publishes it to the scroller. `ensureLayout` followed by
`sizeToFit` grows the frame first, so both the clamp and the scroller see the real
document, and the restored origin is clamped against the *new* height so a shorter sample
cannot land past the end. Ask `textLayoutManager` (TextKit 2) **before** `layoutManager`:
merely reading the latter on a TextKit 2 view drops it into TextKit 1 compatibility mode.

**One width, and a rule before every section.** `AppDelegate.inspectorWidth` (120
characters) drives the section rules, the box art and the padded columns together, so
they cannot drift apart. It is far wider than the 76 it started at because nothing here
wraps — `TextWindowController` gives the text view an unbounded container and a real
horizontal scroller — so width costs only window size, while buying app names,
subroles and pane labels that are not cut off. Note `String.padding(toLength:)`
*truncates* as well as pads, which is why those columns are maximums and why widening
them was the fix rather than a cosmetic change. Every top-level section — each display
included, which is what changed — comes from `inspectorSection`, which puts its rule
**above** the heading, so the break is visible before the title rather than underlined
after it.

**`PaneDiagram` is pure and in `TabPanesCore`, so it is unit-tested.** A renderer that
gets nesting subtly wrong is worse than no diagram at all — it would send someone
hunting a layout bug that is not there. The tests assert the things that would
actually be wrong: nothing overruns the requested width, a nested split is drawn
inside its parent's box only, every pane appears exactly once, and a too-long label
truncates rather than eating a border.

Two details worth keeping:

- **Adjacent boxes share their border cell**, so `n` children of width `w` occupy
  `n·w − (n−1)` and each child starts *on* the previous one's trailing border. Every
  sizing sum accounts for that.
- **Border cells accumulate directions rather than overwriting.** Each box records
  which way its edges run into a cell, and the glyph is chosen at the end. A shared
  vertical border meeting a top edge is then a `┬` and not a corner, with no special
  cases for any depth of nesting — which is what makes the arbitrary-depth case
  correct instead of nearly correct.

End-to-end checklist, run on a two-display setup:
1. Space 1 native, Space 2 tabbed/2-column — switch between them; confirm Space 1 is untouched.
2. Drag Firefox, IntelliJ, Terminal into column 1; confirm three tabs, correct titles and icons.
3. Click each tab 20× in sequence — **confirm no blank frames, no stale rendering, no flicker in IntelliJ or Firefox** (the core regression this app exists to avoid).
4. Trigger a dialog from IntelliJ (e.g. Preferences) — confirm it floats, is not framed, and gets no tab.
5. Add an app to the exclusion list — confirm it floats and that switching to it uses normal Mission Control behaviour.
6. Hold the space-switch hotkey — confirm no input freeze and no queued-up animation backlog.
7. Unplug and replug the second display — confirm layouts restore.
8. Quit and relaunch the app — confirm per-space modes and column membership restore.
9. Enter and exit a native fullscreen space — confirm tab bars hide and reappear correctly.
10. Idle for 10 minutes — confirm <1% CPU and no unbounded memory growth from AX observers.

Added with resizable columns, refit and activation tracking (all still unverified):

11. Two columns — drag the divider; the ghost line tracks the pointer and the windows reframe once, on release.
12. Drag it to the far edge — the narrow column stops at ~12%; nothing collapses or inverts.
13. Three columns — drag the middle divider; the outer column does not shift.
14. Widths survive a space switch away and back, and an app relaunch.
15. Hand-resize a window in a column, then open another app to force a refresh — it keeps its size, and the refit button appears on that column only.
16. Click refit — every window in that column returns to the column frame, the button disappears, and the other column is untouched.
17. Firefox and Terminal in one column: refit them together; confirm Firefox reaches full height over its staged passes and Terminal's cell quantising does not leave the button stuck on.
18. Pointer over a divider shows the resize cursor while another app is frontmost; a click in the gap between two column *headers* hits the divider, not nothing.
19. Cmd-Tab between two apps in the same column — the highlight follows, and stays put rather than snapping back on the next refresh.
20. Cmd-` between two windows of one app in a column — the highlight follows.
21. Cmd-Tab to an app in the *other* column — that column becomes the focused one and the highlights re-level.
22. Cmd-Tab while switching spaces, and Cmd-Tab to an app on a second display — no bounce out of the tabbed space, and the correct display's tab bar updates.
22a. Cmd-Tab from Space 1 to an app on Space 2 of the *same* display — the space switches, the app focuses, **and** the tab bar ends up on the right tab. This is the case the quiet-period guard drops, recovered by `adoptFocusAfterSpaceChange`.
23. Dragging a window into a column still works — the divider must not have broken the drop path.
23a. **Drag a window from a column on display 2 onto a column on display 1.** It must join that column and stay there, not spring back to the display it came from — and it must leave display 2's column, not remain a member of both. Grab it by the title bar and release with most of the window still overhanging display 2, which is the case that fails: the drop target comes from the pointer, eligibility from the frame. Repeat with Firefox, whose staged framing takes several passes to make the frame agree.
24. Native and fullscreen spaces: no dividers, no refit buttons.
24a. **Open Mission Control** (and hover the desktop strip so it expands): no tab bar, no divider, and no drop-zone overlay may be drawn over it. Same for Launchpad and App Expose, which are the same Dock-owned surfaces.
24b. Tab bars must still be visible above ordinary windows, and must still appear on *every* space of their display without being re-created — `.transient` changes how they participate in Spaces and Exposé, so those are the two things it could have broken.

Added with the six directional shortcuts (all still unverified):

25. `⌃⌥←/→` walks focus across every tab of every column on the current display, in flat order, crossing column boundaries; the tab bar highlight and the focused column follow.
26. It stops and beeps at both ends rather than wrapping — since 2026-12-06, at the ends of the *outermost* display (item 101).
27. `⌃⌥⌘←/→` carries the focused window along the same order and it stays focused throughout — **including the step where it changes column**, which is the case `reconcileZOrder` would otherwise steal focus back from.
28. Move a window into an *empty* column with `⌃⌥⌘→`.
29. The desktop shortcut — `⌃←/→` by default, and **not registered at all** where you still have macOS's own "Move left/right a space" on it — switches desktop on the display holding the menu bar; beeps at the first and last desktop; **holding the key does not machine-gun the beep**. It animates now — the fast path was removed because it never actually switched.
29a. **The switch must really land, not just be believed.** After `⌃→`, confirm the screen shows the other desktop's windows *and* that macOS's own `⌃1`/`⌃2` still work afterwards. The removed CGS path passed its own verification while doing neither — that is the regression this guards.
29b. Diagnostics → `space switching` lists the enabled desktop shortcuts and their real chords. Disable "Switch to Desktop 2" in System Settings and confirm the app *still* reaches desktop 2 by stepping, and that `last strategy` says so.
29c. **More than four desktops.** With six or more desktops, `⌃→` must reach every one of them — desktop 5 via its own `⌃5` if bound, and desktop 6+ by stepping. Then disable *every* "Switch to Desktop N" and confirm switching still works entirely by stepping.
29d. Disable the Mission Control shortcuts *and* "Move left/right a space" — the shortcut must beep, name what is not enabled in the log, and show "Last desktop switch did not land" in the status menu, rather than doing nothing.
30. Second display: all six directional actions act on the display with the menu bar and leave the other alone. The palette is the deliberate exception — it is *drawn* at the pointer, wherever that is, and its subtitle names the display it acts on.
31. Settings → Keyboard: record a new chord and confirm it works immediately, with no relaunch. Clear one, confirm it stops working and is *still* clear after quitting and relaunching.
32. Record a **bare** key (accepted, with the orange "taken from every app" warning standing on the row afterwards and gone once cleared); try a bare Return, Enter or Space (rejected, "↩ needs a modifier"); and try a chord already used by another of our actions (rejected, naming it).
33. Record `⌃⌥←` — a chord that is currently bound — and confirm the recorder captures it instead of the old shortcut firing. This is the `HotkeyManager.suspend()` path.
34. Launch once over a `config.json` written by the *previous* build and confirm the per-space layouts survive and Diagnostics reports no quarantine.
35. Native and fullscreen spaces: focus and move do nothing; desktop switching still works.

Added with moving a window to another desktop. 36, 37 and 42 were verified on the live desktop 2026-07-27 (TextEdit, both directions, both columns) **against the relative `⌃⌥⇧⌘←/→` chords, which no longer exist** — the trigger is now the action palette (items 69–77), so the wording below is the palette's and the earlier passes stand only for the machinery underneath:

36. Pick a desktop in the palette's **Send window to** list: the focused window is carried there **and takes you with it**, and is still focused on arrival. Pick the desktop it came from to bring it back. A **non-adjacent** desktop must take one gesture, not several.
37. It joins the **same column number** it left. Move a window from column 2 of a 3-column desktop to a desktop that also has 3 columns; confirm it lands in column 2, is the active tab there, and has *left* column 2 on the desktop it came from.
38. Target desktop with fewer columns: it lands in the last column rather than floating unmanaged.
39. Native desktop at either end — from tabbed to native, and from native to tabbed. Both are allowed, and the tabbed end still puts it in a column.
40. **The apps that customise their title bar are the point of the hit-test.** Try Firefox/Zen, IntelliJ and an Electron app (VS Code, Slack). A tab must never be torn out into a new window — if no candidate point can be trusted the action changes nothing, the palette says so, and the log names every candidate it refused with its role.
41. Fire the palette chord repeatedly, and hold it: it toggles rather than stacking, and a move already in progress swallows the repeat (`alreadyMoving`) rather than queueing a second gesture.
42. The desktop already showing is a **disabled row** — there is no gesture to attempt and nothing to beep at.
43. Disable "Switch to Desktop N" for the target desktop: it disappears from both desktop lists into the collapsed `Desktops N…` row, rather than offering a move that half-performs a drag.
44. **Nothing is ever left stuck to the pointer.** After every case above — including the refusals — click somewhere and confirm no window is dragging, and that the pointer went back where it was.
45. Our own tab bar and divider panels must never be the thing pressed: a move must not activate a tab or start a column resize.

Added with surviving sleep, lock and display reconnection. 46–49 verified on the
live desktop 2026-07-27, three displays: sleep/wake clean first time, and
unplug/replug clean once the restore grace period was added — 47 is what found the
late-move bug above. 50–55 still unverified. Run the first pass with **Dry Run** on,
watching
`/usr/bin/log stream --level info --predicate 'subsystem == "com.mangledbits.tabpanes"'`
throughout:

46. Unplug the second display. Expect `suspend (displays changing)` and then **no
    `refresh` line at all for at least 3 s** — in particular none from the 2 s
    safety-net timer, which is the regression this feature is about — followed by
    one `resumed after displays changing` with a re-home summary.
47. Replug it. Same shape, and the windows macOS returns to it re-join its
    columns rather than staying on the display they were moved to. **Then watch for
    a further fifteen seconds**: macOS moves windows well after the display set goes
    quiet, and any window it moves in that window must be logged as a re-home
    (`#id App: … → … column N`) rather than detached. No window that started on
    another display may end up on the replugged one unless macOS put it there.
48. Lock the screen (⌃⌘Q), wait past 30 s, unlock. Suspension comes from
    `screenIsLocked`, no work happens while locked, and column membership after
    the unlock is **identical** to before — no window on a display it did not
    start on.
49. **The real case:** close the lid with the displays attached, wait, reopen.
    Nothing may be framed until the last display is up, then exactly one re-home
    pass. Turn Dry Run off and repeat.
50. While paused, open the status menu: paused icon, paused header with a live
    elapsed count, and **Restore layout now** resumes immediately.
51. The prompt panel. Readiness is in fact met after an ordinary unplug, so force
    it — hold the machine somewhere space enumeration is unavailable, or lower
    `restorePromptDelay` to 3 s in a debug build. Confirm the panel appears, its
    button resumes, and that it is **not** drawn over Mission Control (open
    Mission Control while it is showing).
52. Hold ⌃⌥→ while paused: no beeps, no action, and it works again on resume.
53. `--inspect` after a resume: every window is in the column its position
    implies, and no space lists a window twice.
54. Diagnostics → `sleep, lock and display settling` names the last system event,
    the current state, and which readiness condition is failing while paused.
55. Change a display's resolution, and change the Dock's size. Both must reframe
    **immediately** — no pause, no hidden tab bars — because the display set did
    not change.

Added with the tiling tree (2026-07-27). Items 56–58 are covered by `swift test`
and by the pre-ship check against the real config; **59–65 were walked on the live
desktop the same day and pass**, as does **65a, walked on 2026-07-28 with the
empty-pane placeholders**. 66–67 are the two that remain — both re-use paths
already verified for a flat row of columns, so they are a regression risk rather than
an unknown. Run the manual ones with **Dry Run** on first and then off, watching
`log stream`:

56. `swift build && swift test`.
57. `--diagnostics`: no regression, and `configuration → schema` reads **3**.
58. **Load the config written by the previous build** and confirm every space's
    layout survives with no quarantine warning. This is the one that would silently
    destroy the user's saved layouts. *Done before shipping: four spaces, every pane
    count, membership count and dragged fraction identical, and identical again after
    a save/reload.*
59. Two columns, then: add a column (3), add another (4), attempt a 5th → **beep**,
    and nothing changes.
60. Split a column → two rows, each with its own header and tabs; the other column
    is untouched. Split again (3 rows), attempt a 4th → beep.
61. Split a *row* into columns — the recursive case. Confirm the nested panes tile
    their parent's box only, and that no pane outside it moves.
62. Close a row → its tabs join the row above. Close the *top* row → they join the
    one below. Close a whole column → they join the column to the left. On the last
    remaining pane the button is not drawn at all.
63. Drag a window into a nested pane. The drop zone is the **pane**, not the whole
    column, and `--inspect` shows it in that pane and no other.
64. Drag a vertical divider, then a horizontal one. The ghost line tracks the
    pointer, the windows reframe once on release, and the cursor is correct on both
    (`resizeLeftRight` / `resizeUpDown`).
65. `⌃⌥←/→` walks every tab of every pane in reading order across a nested tree —
    top row before bottom row, then the next column — and `⌃⌥⇧←/→` carries a window
    through it, including into an empty pane.
65a. **An empty pane shows a frame in its body.** *Walked on the live desktop
    2026-07-28 — passes.* Split so one pane is empty: its body
    shows the accent frame with `Pane N` / `empty`, the number agrees with `--inspect`,
    and its header still says "No windows, drag some windows into this pane". Nest a
    split and leave one leaf empty — the frame fills that leaf's box only and stops at
    the divider gaps. Drop a window in → the frame goes; drag it back out → it returns.
    Drag *over* the layout: the placeholders vanish and only the drop zones are drawn,
    with no doubled fill or doubled text. Park a floating dialog over an empty pane, and
    drag a window across one — both draw *over* the placeholder, with no tint on top of
    them. Switch that desktop to native, and to a fullscreen space → no frame anywhere;
    back to tabbed → it returns. Re-run item 24a with an empty pane on screen. Four
    columns with one empty → the label is dropped rather than overflowing the frame.
66. **Still to do.** Quit and relaunch: the whole tree, its fractions and its
    membership come back.
67. **Still to do.** Sleep/wake and unplug/replug a display with a **nested** tree
    showing. The re-home path resolves panes now, so re-run items 46–49 against it:
    every window must land in the row it was in, not merely the column.

Added with the action palette (2026-07-28). 68 is covered by `swift test` and by the
check against the real config; **69–77 are still to walk on the live desktop**, and 71
is the one the change is *for*:

68. **Load the config written by the previous build**, which names
    `moveWindowToSpaceLeft`/`Right`. No quarantine, no `config.invalid.json`, every
    space's layout identical to a copy taken beforehand, and `--diagnostics` reporting
    seven registered hotkeys (five where `⌃←/→` is left to macOS). *Done: the real
    config loads with no warning and keeps its layout; the unit test
    `a config from the build before the action palette keeps its layout` is the
    regression guard.*
69. `⌃⌥⇧⌘T` → the palette appears **at the pointer**, its accent heading naming the
    window a move would carry and the line below naming the desktop and display it acts
    on. Fire it with the pointer a few points from each screen edge in turn, and on a
    second display: the panel flips rather than sliding and is never cut off or split
    across a bezel. With the pointer on a display that does *not* own the menu bar, the
    subtitle must still name the menu bar's display — that divergence is the design, and
    the naming is what keeps it honest.
70. Click a **non-adjacent** desktop → the window is carried there in one gesture and
    the app follows. The palette must be gone before the move starts (`log stream`
    shows `grabbing at` after the panel has hidden).
71. **The case this is for.** Repeat on an app with a custom title bar that used to
    fail. The log must name the accepted grab point with its role and subrole. If it
    still refuses, the palette must say why and the log must name every rejected
    candidate's role.
71a. **cmux, the app that got both halves of this.** Its title bar is an `AXHostingView`,
    so the whitelist refused every candidate *and* the pick-up check never saw the window
    move. Moving it must now work, with the log showing `grabbing at … on
    AXGroup/AXHostingView` followed by `hold not proven … posting anyway` and then a
    successful release. The control is doing it by hand — press the band beside the close
    button, hold, press the target desktop's shortcut — which works and is where the
    measurement came from.
72. A desktop with **no "Switch to Desktop N" shortcut** appears in neither list; the
    collapsed disabled row names it instead. Enable the shortcut in System Settings and
    reopen the palette → it is a live row in both lists, with no relaunch, and once every
    desktop has one the collapsed row is **gone entirely** rather than empty.
73. Dismissal, all three: select a row; click in another app; press Escape. Nothing left
    behind in any case, and re-firing the chord while it is up closes it. Then the keyboard,
    which changed with the three-region layout: `↑↓` walks the **list** (that is where the
    panel opens focused), `←` steps to the rail and `→` back into the list, `1…N` picks in
    the list from any region, `⇥` reaches the control strip and `←→` walks it, `esc` closes
    from anywhere. The hint line must name exactly the digits that work, and must change as
    the focus moves between the three regions.
73b. **The rail and its list.** Hovering a rail entry swaps the list beside it with no
    click. Sweeping the pointer from a rail entry rightwards into the list must not change
    the list under way. The rail entry whose list is showing stays **softly** marked while
    the selection is down in the list — two full-accent rows at once is the bug to watch
    for.
73c. **Nothing moves while the palette is up.** Sweep the pointer down the rail across all
    three entries: the panel's frame must not change by a pixel, and the control strip must
    stay exactly where it was — the list is the only thing that changes, and a short list
    leaves empty space rather than shrinking the panel. This is the check the layout was
    reordered for; the failure it replaced was reaching for **Quit** and having it slide out
    from under the pointer as the list above it shortened.
73a. **The two lists agree on which desktops exist.** With eight desktops and ⌃1…⌃5 bound,
    both show desktops 1–5 and one dimmed `Desktops 6–8 · no shortcut` — not three dead rows,
    and not one list disagreeing with the other. Its tooltip carries the whole explanation.
    Bind ⌃6 and desktop 6 joins both lists while the collapsed row narrows to `Desktops 7–8`.
    Unbind ⌃3 as well and the row lists them plainly — `Desktops 3, 6, 7, 8` — because the
    range form is only used for a single run; the point is that it must handle a hole and not
    only a tail. On the desktop that is currently showing, `you are here` still wins even with
    no shortcut of its own.
74. **Move window to pane N** on a nested tree → the window lands in that pane and
    `--inspect` shows it in no other. The pane it is already in is disabled.
75. The **Layout segments** in the control strip show the current mode of the **named**
    desktop, change it on a click, dismiss the palette, and read correctly when it is
    reopened. They carry no text label — `Tabbed | Native` names itself — so check the glyph
    beside them has a tooltip. The strip's own background must **not** highlight on hover,
    and the arrow keys must skip the segments while `←→` still walk the buttons beside them.
    Settings opens the same window the status menu opens; Quit quits.
76. On a **native** desktop and on a **fullscreen** space the palette still opens — Quit
    and Settings must stay reachable — and the desktop-move rows are disabled. While
    **paused** (unplug a display) the same, and the restore prompt still draws *above*
    it. **The no-destinations case is the one to look at**: with no display resolvable the
    rail and the list are both absent, and the panel must draw as a header and a control
    strip rather than as an empty split.
77. Re-run item 24a with the palette up: Mission Control, Launchpad and App Exposé show
    nothing of ours. And in Settings › Keyboard: seven rows, the two removed actions
    gone, the palette chord records and clears, and recording it does not fire it
    (`HotkeyManager.suspend`).

Added with the tab right-click (2026-07-28). **78–83 are still to walk on the live
desktop**; 79 is the case the `on display:` parameter exists for.

78. **Right-click a tab that is not the active one** → the palette opens at the pointer,
    its heading names *that* window, and the tab is **not** raised or activated (the front
    window does not change, and the log shows no `tab bar click:`). Its **Move window to
    pane** rows mark that tab's own pane `you are here`, and choosing another moves that
    window — not the focused one. **Send window to → Desktop N** carries that window, named
    in the log.
79. **Right-click a tab on a second display** → the desktop rows count *that* display's
    desktops and the subtitle names it, whichever display owns the menu bar. Move the
    window with one of those rows: it must land on that display's desktop N. This is the
    case `moveFocusedWindow(toDesktop:carrying:on:)` grew its last parameter for.
80. **Right-click the bare part of a header** → nothing at all. **In the break between two
    headers** → the click reaches the window underneath. **On a header button** → nothing:
    no palette, and the button does not fire either.
81. **Toggling.** Right-click the same tab again → it closes. Right-click a *different* tab
    while it is up → it re-opens for that tab. `⌃⌥⇧⌘T` while a tab palette is up → closes
    it.
82. **`Close tab`.** On an app with a save sheet, cancelling the sheet leaves the tab in
    place and the window alive. On an app with no close button, the quit confirmation
    appears **in front**, not behind. The row is absent on a native desktop, and absent
    when the palette is opened by chord with a floating window focused.
83. **The setting tangle.** Turn *off* "close tab on middle-click" in Settings →
    middle-clicking a tab stops closing it, and the palette's `Close tab` row still works.

Added with the onboarding window level (2026-07-28).

84. **Onboarding is never covered by our own furniture.** With permission already granted
    and a tabbed desktop showing, open **Setup** from the status menu on a display whose
    panes have tab bars: the window draws over every header and divider, and stays over
    them across a refresh (switch tabs, drag a divider, split a pane). Its **first click
    works** — press *Grant Accessibility Access…* or a settings button without clicking
    the window first. Then check it does **not** outrank what should beat it: a drag in
    progress still shows its drop zones on top, `⌃⌥⇧⌘T` draws the palette over it, and
    unplugging a display puts the restore prompt in front. And re-run item 24a with it
    open — Mission Control must still show nothing of ours, which the level does not
    affect (`collectionBehavior` decides that, and this is an ordinary window).

    **84b. Granting access, from a copy with none** (2026-12-06). Remove the app from the
    Accessibility list with `−`, relaunch it, and press *Grant Accessibility Access…*: **no
    macOS prompt** appears, System Settings opens **in front of** onboarding, and the app is
    **already in the list** to switch on. If it is missing there, `registerForTrust` is not
    enough on this macOS and the prompt's registration has to come back some other way.
    Switching it on turns onboarding's status to ✓ within a second.

Added with the header buttons' own tooltips (2026-07-28).

85. **The header buttons' tooltips.** Rest on each of them: a label appears below it
    after about half a second, naming it, and never under the tab bar. Slide along the
    group — it follows and re-times rather than stacking four of them up. Then check every
    way out: move off the strip, press a button, right-click a tab, and switch the desktop
    to **Native** while one is up — that last is what `hidePanel` covers, and its failure
    mode is a label left floating over a bare desktop. A header at the **bottom** of a
    display (the lower pane of a row split) must flip its label above the button rather
    than off the screen. Hover `refit` while a window in that pane is hand-resized: the
    button is on a dark blue chip and the label says why. And a **tab's** own tooltip — the full
    title — must still appear, since those are still AppKit's; if they never do, they need
    the same treatment as the buttons did.

86. **The disabled `close` button.** ✅ **Behaviour confirmed on the live desktop
    2026-07-29**, the day it landed; the *appearance* in both modes was settled by the
    offscreen render above, which is what a `screencapture`-less terminal can measure.
    On a desktop with a **single pane**, all four glyphs
    are drawn and the fourth is visibly dim against the other three — check it in **both
    appearances**, since that is where the tint approach failed and the draw fraction is
    the fix. Hover it: **no accent chip**, but the label does appear and says *there is no
    neighbour*. Click it: **nothing happens at all** — in particular the pane must not gain
    focus and no window may come forward, which is what the click being swallowed rather
    than falling through to the header buys. Middle-click and right-click it: nothing —
    no tab closes, no palette. Then split the pane: the same glyph goes to full strength
    and now closes it. Finally, watch the **tabs**: adding the second pane must not move
    them by a pixel, because the plate and its four slots were the same width all along.
87. **Paused means header clicks and close buttons too.** Unplug a display so the app
    pauses, then — from the status menu, before the tab bars hide, or with a stale panel
    — click a pane header and a tab's close button. Nothing is raised and nothing closes;
    the log shows no `pane focus:` or `close tab:` line.

88. **An untitled window is named once.** Open a window with no title (a fresh
    TextEdit document before its first save names itself, so use an app that reports an
    empty `AXTitle`). The status menu's tab list reads `Foo`, not `Foo — Foo`, and the
    palette header agrees. Both come from `WindowNaming.qualifiedTitle`.

89. **Drags ignore a fullscreen space.** Put an app fullscreen on one display and drag a
    window over it from a tabbed display. No drop zones appear there, and releasing over
    it detaches the window as a drop outside any pane would — the same answer every other
    "is this space managed" check gives (`dropTarget(on:)`).

90. **Onboarding offers one settings button.** Open onboarding from the status menu:
    the only button beside *Grant* is **Open Keyboard Shortcuts**. An "Open Display
    Settings" button that opened Accessibility › Display — where Reduce Motion lives —
    outlived the recommendation it belonged to until 2026-12-05.

91. **A shortcut ticked but never re-keyed still counts.** On a machine whose "Move
    left/right a space" are enabled with their factory chords (preferences hold only
    `enabled = 1` for ids 79–82), Diagnostics shows `step one at a time left ⌃←, right ⌃→`
    — not `DISABLED` — and `⌃←/→` steps desktops. Settings shows `⌃←/→` as handled by
    macOS itself.

92. **Dry Run covers sending a window to a desktop.** With Dry Run on, the palette's
    *Send window to → Desktop N* moves nothing: no press, no desktop switch. It beeps, the
    palette says `dry run is on — the window would have been carried to desktop N`, and the
    log has `DRY RUN would carry … to desktop N`. Toggling Dry Run from the status menu takes
    effect on the very next action, without a refresh in between.

93. **Our own windows are never tabbed.** Drag Diagnostics (or Settings, or the Inspector)
    over a pane and let go: nothing is dropped, no drop zone is drawn, and the log has no
    `drop: … TabPanes` line. The Inspector lists the window as floating with
    `this app's own window`. The rule lives in `WindowClassifier.ownPID`; it was written out
    at three call sites and missing from the drag path, which is how the 2026-12-05 log
    shows `drop: #482 TabPanes unmanaged → pane 1 of 2` five times.
94. **A switch that lands slowly is not reported as failed.** Press `⌃→` and pick desktops
    from the palette a dozen times: every one logs `switched to desktop N in …ms`, none
    logs `did not land`, and the status menu never shows "Last desktop switch did not
    land" after a switch that visibly happened. The verify used to read the index once at
    0.35 s, the length of the transition itself.
95. **Swift 6 changed nothing visible** (2026-12-05). The app is main-actor by default,
    every delay is a `Task` rather than a `Timer` or `asyncAfter`, and the desktop move is
    one `async` function. Walk the core paths once: tab switch, focus/move hotkeys, a
    drag into a pane, a divider drag, the palette's *Send window to* (Safari or TextEdit),
    onboarding's live permission check, and sleep/wake. The log lines are unchanged, so a
    `log show` against an older session should read the same.
96. **Tabs drag and drop** (2026-12-05). In a pane with three tabs, drag the first along
    its header: an accent bar follows the gaps, the dragged tab stays in place at a third
    of its strength, and letting go after the third tab logs `tab drag: … → pane 1 of N,
    tab 3 of 3` and redraws the order. Letting go in either gap beside the tab itself
    logs `dropped where it was`. Drag a tab onto another pane's header — on a second
    row, and on a second display — and it lands between the two tabs the bar was
    between, with its window framed to that pane and frontmost. Drag one onto a pane
    *body*: the pane lights as for a window drag and the tab joins the end. Let go over
    the bare desktop: nothing changes, nothing is detached. A short shaky click still
    just selects the tab. A drop zone dragged from a header onto its pane body and back
    must not vanish mid-drag (`DropZoneOverlay.hideOverlay` used to order out a panel
    that had been re-shown during its fade). A translucent copy of the tab rides under
    the pointer, held where it was grabbed, over headers, pane bodies and the lit drop
    zone alike, and is gone the moment the button is released. Switch desktops with
    `⌃→` mid-drag: the copy goes, the log says `tab drag: … cancelled`, and the empty-pane
    placeholders come back.
96a. **A tab dragged to another desktop brings its window.** Press a tab on desktop 2,
    switch to desktop 1 with the button still held, and drop on a pane's header: the
    log shows `is on desktop 2 — fetching it to desktop 1`, the screen goes back to
    desktop 2, the window is carried to desktop 1 and lands in the slot the bar marked.
    Same for a drop on a pane body (it joins the end). Until 2026-12-05 the header drop
    logged `unmanaged → pane 1 of 2, tab 4 of 6` and the window never moved. With Dry
    Run on, nothing switches and the refusal names Dry Run.
97a. **A JetBrains dialog floats.** In IntelliJ open Run → Edit Configurations: the
    dialog appears where IntelliJ puts it, gets no tab, and the Inspector lists it as
    `floating — a dialog's title bar (no fullscreen button, cannot minimize)` with an
    `ax:` line of `buttons=close,min-,zoom`. The project window stays in its pane the whole
    time, its row reading `buttons=close-,min-,zoom-,full-` while the dialog is up. Closing
    the dialog changes no tab.
97b. **Furniture is drawn in the window order.** Open IntelliJ's Run → Edit Configurations
    across the gap between two panes and up over a pane's tab strip: the dialog draws over
    the divider bar and over that header, which stay visible everywhere the dialog is not.
    Click a tab in another pane, Cmd-Tab between apps, move the dialog: the furniture stays
    above every tabbed window and below the dialog throughout. Away from the dialog the
    divider lights on hover and resizes the panes — never a window (the regression a
    below-windows divider caused) — and a drag draws its preview over every window. An
    untabbed window behind the panes (System Settings, 2026-12-05) changes nothing.
97c. **A blocked window keeps its tab.** With IntelliJ's Run/Debug Configurations open,
    the project window's tab stays in its pane's header, and the log shows `#… IntelliJ IDEA
    keeps its tab though it now reads as …` (naming the attribute that flipped) and, after
    the dialog closes, `reads as tabbable again`. Minimizing a tab still removes it, and the
    log says why (`stops holding its tab: minimized`), not "tabbable again". The Window
    Inspector lists it as `tabbable (held — reads as …) — P1 tab 1/2`, not floating.
    Make a held window fixed-size with no dialog up (or close the dialog while the subrole
    stays wrong): it floats, logged as `has no dialog left to blame`.
97. **After a move, the moved window's pane is the focused one.** Drag a window — or a
    tab — from pane 1 into pane 2, and carry one across with `⌃⌥⇧→`: each time the log
    shows at most one `focus followed` line afterwards, never a Calendar / Safari
    alternation, and the focused header is the pane the window went *to*. The 2026-12-05
    log had eight alternating lines in 52 ms ending on the window that was left behind.

98. **Open at login** (2026-12-06) — *verified on the live desktop the same day.* From the installed copy, tick Settings › General ›
    *Open TabPanes at login*: it appears in System Settings › General › Login
    Items, and after logging out and in the app is running. Switch it off there and return
    to Settings: the box stays ticked with the orange *waiting for you to allow it* note,
    because a user-disabled item reads as `requiresApproval`. Remove the app from the list
    with `−` instead: the box comes back unticked. From `dist/` the box is disabled and names
    `--install`. The same control in onboarding agrees with Settings.

99. **The installer disk image** (2026-12-06). `./scripts/build-app.sh --dmg`, then open
    `dist/TabPanes-0.2.0.dmg`: the window opens without toolbar or sidebar, the
    app and `Applications` sit either end of the drawn arrow, the caption is below them and
    nothing is clipped at the bottom edge. Check it in **dark mode too** — Finder draws the
    icon labels itself, in the appearance's text colour, over our light background. The
    volume shows the app icon on the desktop and in the sidebar. Drag the app onto
    `Applications`, eject, open it from `/Applications`: onboarding appears, and Settings ›
    General's open-at-login box is enabled. *Built and inspected from the shell on
    2026-12-06 (contents, flags, layout file, signature); the window itself is unverified.*

100. **Reset all settings** (2026-12-06). Change the tab bar height, a shortcut and the
    Always Float list, tick Dry run, then Settings › General › *Reset All Settings…*: a sheet
    asks first and *Cancel* changes nothing. *Reset* puts every one back except the Always
    Float list, which is unchanged — the window
    redraws on the tab it was on, the Keyboard rows show the default chords and they fire,
    the headers return to 26 pt — while every tabbed desktop keeps its panes and its windows
    in them, and Open at login is as it was. The log shows `settings: reset all to
    defaults`. *Unit-tested (`ResetPreferencesTests`); unverified on the live desktop.*
    Then Always Float › *Restore Defaults…*: after its own sheet the list is the default
    set again, an app you added there floats no longer and tabs on the next refresh, and
    nothing on the other tabs moved.

101. **Focus and move cross onto the next display** (2026-12-06). With two tabbed displays
    side by side, `⌃⌥⇧→` on the last tab of the left display's last pane carries the window
    to the **front of the right display's first pane**, still focused; the log shows
    `move right onto <display>:` naming both spaces, and the window does not spring back
    (the claim). `⌃⌥⇧←` from there takes it back to the **back of the last pane**. `⌃⌥→`
    walks focus across the same way, and a further press continues on the new display.
    Switch the right display's desktop to native: both now stop with a beep, and the log
    says so. Rearrange the displays in System Settings (swap sides, then put one diagonal)
    and confirm the direction follows the arrangement. *Verified on the live desktop the
    same day — every step above, including the next press continuing on the new display.*
102. **About** (2026-12-06). From the status menu, *About TabPanes* opens
    macOS's standard About panel **in front**, with the icon, name and version
    (`0.2.0`) — even when another app was active. The same from the button at the bottom of
    Settings › General, where the panel lands over the Settings window. Diagnostics prints
    the same version on its third line; a bare `swift build` executable prints `unbundled
    build`. The standard panel, not one of ours: the name and version are read from
    the `Info.plist` `build-app.sh` writes, so there is no second copy to drift.
    Since 2026-12-19 it says it is free software under the GNU GPL v3 and links to the
    license, the website, the source code and support; every link opens in the default
    browser or mail app. The license is named once and the version has no `(0.4.0)` after it:
    the panel's own copyright and build-number fields repeated both, so they are passed empty
    (2026-12-24).
103. **No gate, one request** (2026-12-19, changed and verified 2026-12-24). On a fresh copy with Accessibility already
    granted and a desktop set to Tabbed, launching lays the desktop out at once: no setup
    window, the shortcuts work, and the status menu is the full menu. Without Accessibility,
    setup opens on the grant step and granting it starts the app. Little Snitch or
    `nettop -p TabPanes` shows `api.github.com` at launch, once a day and each time
    *Check for updates* is turned on, and nothing else; with it off, no connection at all.
104. **Many tabs** (2026-12-13). Open 13 or more windows in one pane: every one has a tab.
    Then set Settings › Layout › *Minimum tab width* to 220, which overflows with a handful;
    the tab bar follows the stepper live. On the first tab there is only `»N`, on the last
    only `«N`, in the middle both, and each menu lists exactly the N tabs past its end.
    Choose one: it comes to the front, the strip slides just far enough to show it, and the
    log says `tab overflow menu:`. Click a drawn tab: the strip does not move. Walk with
    `⌃⌥→` past the last drawn tab: the strip follows. Drag a tab onto `«`, then `»`: the
    button lights up, and the tab becomes the pane's first, then its last.
105. **Tab close buttons** (2026-12-13). Press `×` on a background tab: its window closes
    without coming to the front first. Press one, slide off and release: nothing. On a
    document with unsaved changes, cancel the save sheet: the tab is still there. Turn off
    Settings › Layout › *Show a close button on every tab*: the buttons go at once, and
    middle-click still closes.
106. **Back to a floating app** (2026-12-13). Open System Settings and click a tab, so that
    it is covered. The first header button is blue, with a 1: press it, choose System Settings, and it
    comes to the front. With two such windows of one app open there is one row, and both
    come forward. Open System Information: it is listed too. Drag a tabbed window's title
    bar out of its pane: whatever has no tab afterwards is in the menu. With IntelliJ's
    Run/Debug Configurations up, choosing IntelliJ brings the dialog forward. Close them
    all: the button dims, and its tooltip says why.
107. **Tabs follow a rename** (2026-12-24). Tab VS Code, then open another file in it: the
    tab's title changes to match within a moment, with nothing moving. Same for Terminal
    running a command that sets the title.
108. **Floating tabs** (verified 2026-12-24). Turn on Settings › Layout › *Give
    floating windows a tab too* with System Settings open: it gets a tab with the floating
    glyph, does not move, and the first header button still lists it. Click another tab and
    back: it comes forward, unmoved. Drag its window over a pane: no drop zones, and the tab
    stays. Drag its *tab* to another pane, switch the setting off and on: the tab returns to
    that pane. Drag the window to a second display: its tab follows. Drag the tab there
    instead: a beep. Open and close IntelliJ's Run/Debug Configurations: it has a tab while it
    is up, the project window keeps its own, and closing it raises no other window.
    On that run the closed dialog's tab sometimes stayed about 2 s: the log has a refresh at
    the close with the dialog still tracked, then the 2 s safety net removing it.
    `WindowRegistry.notifyChanged` now reads the window list at the end of its delay (0.1 s,
    was 0.06) rather than when the notification arrives. Confirmed on the live desktop
    the same day: the dialog's tab comes and goes almost at once.
109. **Back from the Dock** (verified 2026-12-24). With two panes, minimize a window of
    the fuller one and restore it: it returns to that pane, not to the emptier one.
110. **Update notice** (verified 2026-12-24). Needs a full release on GitHub newer than the running
    build: build with a lower number in `VERSION` to get one. Within seconds of launch the
    icon has a dot on every menu bar, the tooltip has a second line, and the menu starts with
    *Update available*, which opens the release page. Untick Settings › General › *Check for
    updates*: dot and line go at once. Tick it: they return. Untick it, *Reset All
    Settings*: still unticked. Launch offline: no message, and the notice appears once
    connected.

#### What the log records, and why the tab model is in it

Added 2026-07-28. The log already had the drag operations and every hotkey firing, but a
**tab switch left no trace at all** — so "the click never reached us", "the switch ran and
the window did not come forward" and "the model followed the screen a moment later" were
indistinguishable after the fact, which is the same gap that made hotkeys undiagnosable
before `hotkey → …` existed.

Every change to the tab model now logs one line, in a shared shape: `#1373 cmux` (an id
alone cannot be recognised in a log, a name alone cannot be correlated with `--inspect`)
plus `pane N of M`, the same numbering the box art, the `pane N` sections and the
`P3 tab 1/2` locators use.

| line | what it answers |
|---|---|
| `tab bar click:` / `tab overflow menu:` / `menu:` / `focus right:` | a switch, and the tab it replaced. The **source** is a parameter on `activateTab` because five paths reach it — a tab bar, its overflow menu, the status menu, a keyboard walk, a drag — and nothing in the resulting state says which |
| `move right:` | the pane the window left and the one it joined. The *same* pane twice is a reorder within a pane, which is otherwise indistinguishable from nothing having happened |
| `drop:` / `palette:` / `arrived from another desktop:` | one line per membership change, wherever it came from — `assign` owns it, so `DragCoordinator.windowDragEnded` no longer logs its own near-duplicate |
| `pane focus:` | a header click, and which window it raised — or that the pane was empty and nothing was |
| `close tab:` | the close button was pressed. The tab deliberately outlives that until the window really goes, so the *absence* of a later disappearance is how a cancelled save sheet is told from a window that vanished |
| `focus followed:` | Cmd-Tab, Cmd-\` or a click on a window: the model following the screen. Logged only when the pane or the active tab actually changed, so switching apps back and forth does not fill a 500-entry tail |
| `action palette:` | which trigger opened it — `shortcut` or `tab right-click` — and the window every row will act on. Two triggers resolve the subject two different ways, and the panel on screen looks identical either way |

The refusals are logged too — `is at the right end of the tab order, and there is no
display to the right` (or what the display there shows), `nothing
focused to start from` — because the caller's beep with nothing in the log reads as a
dropped keystroke rather than as the end of the list.

**The in-app tail pads its category column** (`RecentLog.categoryColumn`), so every
message starts at the same character in the monospaced panel; with a bare
`[\(category)]` the text jumped between `[app]` and `[platform]` and a screen of lines
could not be read down. `padding(toLength:)` truncates as well as pads, so a category
longer than the column is silently *cut* and the number must grow with it — `LogTests`
asserts both the alignment and that every declared category still fits.

**Regression guard for private APIs** — a diagnostics panel listing each private symbol and whether it resolved, so an OS update that breaks one is immediately visible rather than presenting as mysterious misbehaviour.

## Known risks

- **Stacking hypothesis** — **confirmed** by Phase 0: 100 switches between IntelliJ and Firefox, 0 failed raises, no self-inflicted re-layout, no blank frames, with Firefox fully occluded each time IntelliJ was raised. Residual risk is per-app framing (Firefox refusing a column-sized rect), not the stacking mechanism itself.
- **Private symbol breakage on OS updates** — every call site has a fallback; diagnostics surface it.
- **Dock state desync from `SetCurrentSpace`** — **this risk materialised, and was worse than anticipated.** The call does not perform a transition at all; it desyncs the display from CGS and breaks macOS's own switching until the user reaches for Mission Control. Neither focus reconciliation nor the post-switch verification mitigated it, because the verification read back the field we had just written and so always passed. The call has been removed; switching now goes through the OS's own Mission Control shortcut. The lesson worth keeping: **never verify a private-API write by reading the state that write sets.** Verify against independent ground truth — here, the per-space on-screen window list.
- **AX-hostile apps** that refuse resize or report misleading subroles — handled by the learned strategy ladder, then by centring whatever size the app accepts inside its column. Phase 0 confirmed this is the common case, not the exception: of three apps tested, only IntelliJ took the exact rect.
- **`.canJoinAllSpaces` tab panels over system UI** — two distinct cases. *Fullscreen spaces*: must explicitly hide on fullscreen space activation. *Mission Control*: **this one bit.** The panels were `.stationary`, which AppKit documents as "unaffected by exposé, stays visible" — an explicit opt-out — so Mission Control's desktop-preview strip was drawn under our tab bars. Fixed with `.transient` ("floats in spaces, hidden by exposé"), so no Mission Control detection, notification, polling or private API is needed at all. Lowering the window level was tried first and did nothing: **the collection behaviour decides Exposé participation, the level does not.**
- **Activating an app can move the user between spaces.** Found in the first real
  session: switching to a tabbed space bounced straight back to the previous one,
  every time. Two causes, both fixed. (1) Focus reconciliation ran 20 ms after the
  switch, when the on-screen window list still described the space being *left*, so
  it activated an app from there and macOS followed it back. It now runs only after
  the switch is verified, and only when nothing on the target space already holds
  focus. (2) The window inventory is per-space, and `refresh` was reusing the cache
  from the previous space, so it could raise — and therefore activate — a window
  that had been left behind. The inventory is now re-read on every space change,
  raising is suppressed for a 0.4 s quiet period afterwards regardless of which
  code path asks, and a window that is not in the on-screen list is never raised.
