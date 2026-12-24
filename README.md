# TabPanes

- [TabPanes homepage](https://mangledbits.com/tabpanes)
- [Support development](https://mangledbits.com/#support)

A macOS menu-bar agent that adds **tiled panes and tab bars on top of your real
Mission Control Spaces**. It augments Spaces rather than replacing them: each
Space (per display) is either `native` — completely untouched — or `tabbed`, with a
recursive tree of panes, each holding a stack of windows behind a tab bar. Any pane
splits into columns or rows from the buttons on its own header.

Design and rationale: [`specs/tab-panes.md`](specs/tab-panes.md).

## Project goals

TabPanes does one thing: it is a **tabbed window manager** for the Spaces macOS already
has. These goals decide which contributions are accepted.

- **Tabbed or native, and nothing else.** A desktop is either tabbed panes or left
  completely alone. Other window placement models are out of scope: no floating-grid
  snapping, no master/stack, no scrolling or automatic tiling layouts.
- **Keyboard and mouse are both first class.** Everyday navigation, such as switching
  tabs, moving windows and changing desktops, should work well with either one.
- **As little configuration as possible.** It should work without opening Settings. A
  good default is better than a new option, and an option has to show that no single
  default can suit everyone.
- **Simple window rules.** A window gets a tab or it floats, for a reason that fits in one
  sentence. Complicated rules interact, and then windows do strange things nobody can
  explain, so there is no per-window rule language, title matching or scripting.

| Likely to be accepted | Will be declined |
|---|---|
| Bug fixes, and support for apps that resize or raise oddly | A new layout or placement model |
| Better keyboard or mouse navigation of tabs, panes and desktops | Rule systems that match on titles, sizes or patterns |
| Better defaults, and changes that remove a setting | Settings for what a good default could handle |
| Clearer messages, diagnostics and documentation | Anything that needs Screen Recording, SIP turned off, or a network connection beyond the update check |

If you are not sure a feature fits, [open an issue](https://github.com/DW8Reaper/tab-panes/issues)
before writing the code.

## Why the tabs render correctly

There is no macOS API to reparent another app's window into a tab container, so
tabs must be simulated. The usual approach — moving inactive windows offscreen or
minimizing them — is what makes IntelliJ, Firefox and Electron apps stop painting
or repaint wrongly, because an offscreen window loses occlusion-driven rendering
and every switch forces a move plus a re-layout.

This app instead gives **every window in a pane the identical frame** and
switches tabs by changing **z-order only**:

- nothing moves on a tab switch — no re-layout, no offscreen render path;
- covered windows are merely occluded, the ordinary everyday macOS case that
  every app already handles;
- raising uses the public Accessibility API (`kAXRaiseAction` plus app
  activation).

## Permissions

**Accessibility only.** Window titles come from the Accessibility API
(`kAXTitleAttribute`), never `kCGWindowName`, so **Screen Recording is never
requested**. SIP stays fully enabled: no scripting addition, no code injection,
no sudoers entry, no reduced security.

Three private SkyLight symbols are used, all read-only: space enumeration, space
identity and which display owns the menu bar. Each is resolved with `dlsym` at
launch and every call site has a fallback, so an OS update that removes one degrades
behaviour instead of crashing. Nothing private is *written* — space switching drives
macOS's own Mission Control shortcut, because the private setter updates window-server
bookkeeping without actually moving the display (see the spec).
`Diagnostics…` in the menu lists exactly what resolved.

## Installing

1. Open the `.dmg` and drag **TabPanes** into **Applications**, then open it from there.
2. Setup shows **Grant Accessibility Access…**. Press it to open System Settings at the right pane: **Accessibility** up to
   macOS 26, **Device Control and Data Access** from macOS 27.
3. Turn on **TabPanes** in that list.

### macOS 27.3 and later

macOS 27.3 asks two more questions when you turn TabPanes on:

1. **Choose Apps for "TabPanes" to Control.** Choose **Override System Protections**.
   TabPanes arranges the windows of every app, including apps you open later. If you
   choose **Choose Apps**, it can only work with the apps you pick.
2. **Your Mac will not be able to protect your data from "TabPanes".** This lists
   everything the permission *could* allow. Read it, then press
   **Allow System & App Protection Override**.

That list is macOS describing the whole permission, not what TabPanes does with it.
TabPanes reads window positions, sizes and titles, moves and raises windows, and watches
mouse presses so it can tell when you drag a window. It does not read what is inside your
windows, record your screen or read what you type. See [Privacy](#privacy).

### After a macOS update: remove it and add it again

A macOS update can leave TabPanes listed and switched on while macOS no longer honours
the switch. This happened going to 27.3, and signing and notarizing the app does not
prevent it. Setup says access is not granted, while System Settings shows TabPanes
switched on with nothing to say it no longer works. To fix it:

1. In **System Settings › Privacy & Security › Device Control and Data Access**
   (**Accessibility** before macOS 27), select **TabPanes** and press **−** to remove it.
2. Press **+**, choose **/Applications/TabPanes.app**, and answer the two questions above.

## Building

Requires Xcode (or Command Line Tools) with Swift 6 and macOS 14+.

```bash
swift test                                # unit tests for the pure core
./scripts/build-app.sh                    # release build → dist/TabPanes.app
./scripts/build-app.sh --run              # build and relaunch
./scripts/build-app.sh --debug            # debug build, faster to iterate on
./scripts/build-app.sh --icon             # re-render the app icon first
./scripts/build-app.sh --install          # release build → /Applications
./scripts/build-app.sh --dmg              # release build → dist/TabPanes-<version>.dmg
./scripts/build-app.sh --dmg --notarize   # release build → dist/TabPanes-<version>.dmg and notarized with apple
```

`--install` quits the running app, copies the release bundle to
`/Applications/TabPanes.app`, and reminds you to grant Accessibility to that
copy. It **refuses `--debug`**, since the installed app is the one you grant permission
to and launch at login. Combined with `--run` it opens the installed copy, not the one
in `dist/`. To have it open at login, tick **Settings › General › Open TabPanes
at login** (also offered during setup); only a copy in `/Applications` or
`~/Applications` can turn it on.

`--dmg` builds the standard drag-to-install disk image: a Finder window with the app,
an arrow and the Applications folder. It uses only `hdiutil` and Finder; the first run
asks to let your terminal control Finder (System Settings › Privacy & Security ›
Automation), which is how the window layout gets written. It refuses `--debug` too.

**Signing.** With a *Developer ID Application* certificate in the keychain, the build
uses it automatically — hardened runtime, secure timestamp — for the app and the image;
without one it falls back to ad-hoc. `SIGN_IDENTITY` overrides the choice (a certificate
name or SHA-1, or `-` to force ad-hoc).

`--notarize` is `--dmg` plus notarization: it submits the image to Apple, waits, and
staples the ticket to the image and to `dist/`'s app, so the image opens on any Mac
without a Gatekeeper prompt. It needs notarytool credentials stored once in the keychain:

```bash
xcrun notarytool store-credentials passwords-notary \
    --apple-id you@example.com --team-id <TEAMID>   # prompts for an app-specific password
```

(`NOTARY_PROFILE` names a different profile.) An image built without `--notarize`, or
ad-hoc, is blocked on another Mac's first open: System Settings › Privacy & Security ›
**Open Anyway**.

**Publishing.** The update check looks at GitHub's latest *full* release. One marked as a
pre-release, or a tag with no release, notifies nobody. The release's tag has to be the
version number, such as `0.4.0`.

The app icon is **drawn, not stored**: `scripts/make-icon.swift` renders every size
in the iconset at its native pixel dimensions rather than downsampling one image.
`Resources/AppIcon.icns` is committed, so an ordinary build needs no rendering step —
edit the script and pass `--icon`.

SwiftPM cannot produce an app bundle on its own, and macOS grants Accessibility
permission only to bundles — `scripts/build-app.sh` wraps the built executable
with an `Info.plist` (including `LSUIElement`, which keeps it out of the Dock)
and signs it.

> **Ad-hoc signing and repeated permission prompts.** An ad-hoc signature changes
> identity on every rebuild, so macOS asks for Accessibility again each time. A
> certificate does not: a Developer ID is picked up automatically, and without one a
> self-signed code-signing certificate from Keychain Access does the same job:
> `SIGN_IDENTITY="Your Cert Name" ./scripts/build-app.sh`.

### Headless checks

```bash
./.build/debug/TabPanes --diagnostics   # no permission needed
./.build/debug/TabPanes --inspect       # needs Accessibility
```

`--diagnostics` prints permission state, every private symbol and whether it
resolved, the enumerated Spaces per display, and space-switching health, without
launching the UI. Worth running after each macOS update.

`--inspect` dumps the live window model once — every on-screen window with its
subrole and whether it is tabbable or floating, and why. It mutates nothing, and
works from a terminal that already has Accessibility permission, so the model and
classifier can be checked before granting anything to a GUI bundle.

## Using it

The menu-bar item shows the current Space's layout and lets you:

- switch the current Space between **Native layout** and **Tabbed layout**;
- jump to any tab, or any desktop;
- refit windows and reset pane sizes;
- open **Settings**, the **Window Inspector** and **Diagnostics**;
- toggle **Dry Run**, which logs every intended window move without applying it.

Panes are shaped from the buttons on each pane's own header — split into columns or
rows, or close a pane — and resized by dragging the divider between them. There is no
"make N columns" action, deliberately: it would have to rebuild the layout as a flat
row, silently discarding any nested split.

Drag a window over a pane while in tabbed mode to see drop zones; release to make it a
tab in that pane. Drag it back out to detach it.

Tabs shrink to fit, down to a minimum width you can set in Settings › Layout. When a
header runs out of room, `«4` and `»3` buttons at its ends list the tabs hidden on that
side. Each tab has a close button, which you can turn off in the same place.

Some windows never get a tab: apps on the *Always Float* list, dialogs, fixed-size windows.
The first button on a pane's header lists the apps that have one open on this desktop, to
bring it back to the front.

### The action palette

`⌃⌥⇧⌘T`, or a **right-click on a tab**, opens a floating palette at the pointer. It is how
a window is carried to another desktop, and it gathers the actions worth reaching without
the mouse.

A strip of controls across the top, for the things that need no destination chosen — the
**Tabbed / Native** layout, **Settings**, **Quit**, and **Close tab** when you opened the
palette by right-clicking a tab. Below it, a list of **destinations** with the chosen one's
contents beside it:

- **Send window to** any desktop — it goes there and takes you with it;
- **Switch desktop**, without moving anything;
- **Move to pane**, on the desktop in front.

The controls are above the destinations, and the panel keeps one size the whole time it is
open, so nothing you are reaching for moves as you browse the lists.

The header names the window every row will act on, with its icon, the desktop and display
it belongs to, and which tab of which pane it is. The chord means the focused window on the
display holding the menu bar; right-clicking a tab means **that** tab, on **that** tab's
display, without activating or raising it — so you can send a window you are not using to
another desktop, and leave what you are working on in front.

A row that cannot work is shown disabled with the reason. Desktops you have not given a
**Switch to Desktop N** shortcut to are not listed at all — that one keystroke is how both
switching and sending work — and appear instead as a single dimmed row naming them, so you
know which numbers to bind. Enable one in System Settings and it shows up immediately.
From the keyboard: `↑↓` walks the list, `1…N` picks from it directly, `←` and `→` move
between the list and the destinations beside it, `⇥` reaches the controls at the top,
and Escape closes.

Moving a window between desktops is a synthetic version of the gesture macOS itself
supports — hold the window, switch desktop, release — because **no private API can move
another app's window between desktops**; all of them return success and do nothing.
It takes about 0.85 s, of which ~340 ms is macOS's own transition, and a refusal is
put on screen rather than only beeped.

### Default shortcuts

Seven actions: six on the two axes you actually move along — desktops, and windows —
and the palette, which is where anything with a *destination to name* lives. One ladder
on the arrow keys, a modifier per rung as the action does more.

| Shortcut | Action |
|---|---|
| `⌃←` / `⌃→` | Previous / next desktop |
| `⌃⌥←` / `⌃⌥→` | Move focus one window along, left or right |
| `⌃⌥⇧←` / `⌃⌥⇧→` | Carry the focused window one place along |
| `⌃⌥⇧⌘T` | The action palette |

Focus and move walk a single flat left-to-right order over **every tab of every
pane** on the display holding the menu bar, so they cross pane boundaries: from
pane 2's first tab, one step left is pane 1's *last* tab. A pane split into rows is
visited top row then bottom row before the next column starts. Both stop at the ends
rather than wrapping, as does desktop switching, and beep when they do.

`⌃←/→` is macOS's own factory chord for switching spaces, taken on purpose. If you
still have "Move left/right a space" enabled on it, ours is not registered at all —
macOS does the switching and the tab model follows, and Settings says so rather than
showing a shortcut that only looks live.

All seven are remappable under **Settings → Keyboard**: click a shortcut to record a
new one, Escape to cancel, Delete to clear it. A cleared shortcut stays cleared.

A shortcut with **no modifier** is allowed — `F13` is a good one — but be aware that a
global shortcut takes its key from every app while it is bound, so a bare letter or
digit means you can no longer type that character anywhere. The row warns you, and
**Clear** undoes it. Return, Enter and Space are refused on their own, because losing
one of those would leave you unable to work the machine at all.

Desktop switching drives macOS's own Mission Control shortcuts, so at least one of
them must be enabled in System Settings → Keyboard → Keyboard Shortcuts → Mission
Control (onboarding checks this, Diagnostics lists every chord it found). A desktop
with a **Switch to Desktop N** shortcut is reached in one jump; any other is reached
by stepping with **Move left/right a space**, so there is no limit on how many
desktops you can have. Each switch shows macOS's own desktop transition.

### What never gets tabbed

Dialogs, sheets, popovers, panels, non-resizable windows, fullscreen windows and
anything with an unrecognised Accessibility subrole always **float**: never
framed, never stacked, and without a tab. Add whole apps to the always-float list
under Settings → Always Float. Switching to a floating window behaves exactly as
macOS normally does.

To reach them from the tab bar as well, turn on Settings → Layout → *Give floating
windows a tab too*. Their tabs work like any other, marked with a small window symbol,
and the windows themselves are still never moved or resized.

## StackSpike, the diagnostic tool

A standalone command-line tool, not part of the app, for measuring how real apps
respond to being framed and stacked. It began as the test of the stacking
hypothesis the design rests on, and `stack` still runs that test:

```bash
swift build --product StackSpike
./.build/debug/StackSpike list
./.build/debug/StackSpike stack "IntelliJ" "Firefox" --iterations 50
```

It stacks the named windows at one frame, alternates raising them, measures the
time until each actually reaches the front of the window-server z-order, reports
which participants end up *fully* occluded (the case that matters), and flags any
app that moves or resizes *itself* on raise. The terminal running it needs
Accessibility permission.

**Result:** PASS — IntelliJ + Firefox, 100 switches, 0 failed raises, 28.3 ms
median, no drift, no blank frames, with Firefox fully occluded on every IntelliJ
raise. Details and the two remaining follow-ups are in the spec.

When an app refuses the frame it is given, find out what it *will* accept:

```bash
./.build/debug/StackSpike probe Firefox
```

This tries each resize strategy in turn — size only, position only, both orders,
size twice, unzoom first, settle-then-retry — reports which achieved the target,
and puts the window back where it was.

## Layout

```
Sources/TabPanesCore/       pure, AppKit-free: pane tree, layout engine,
                            classifier, pane model, config store (all unit-tested)
Sources/TabPanes/
  App/                      delegate, menu bar, onboarding
  Platform/                 SkyLight + AX bridges, displays, hotkeys, event tap,
                            space switcher, window-to-desktop mover
  Model/                    space and window registries
  Layout/                   placement, tab controller
  UI/                       tab bar panels, pane dividers, drop zones, empty-pane
                            placeholders, the action palette, settings,
                            hotkey recorder, text windows
Sources/StackSpike/         command-line diagnostic tool: list, stack, probe
Tests/TabPanesCoreTests/    unit tests
```

The pure core is separated from the platform layer specifically so the geometry
and classification rules — the parts with real logic — are testable without a
live desktop.

## Privacy

TabPanes collects nothing. Its settings stay on your Mac, in
`~/Library/Application Support/TabPanes`.

It uses the internet for one thing: when it starts, once a day while it runs, and when
you turn the check on, it asks GitHub for the number of the latest release. If that is newer than yours, the menu bar icon
gets a dot and its menu offers the download page. Nothing is downloaded or installed. The
request carries no version, settings or identifier, only the name `TabPanes`. GitHub sees
your IP address, as it does for any visit, and its privacy policy covers that. To stop it, turn off
**Settings › General › Check for updates**; TabPanes then never connects to the internet.

What you share yourself is outside the app. A GitHub issue is public, and GitHub's
privacy policy covers it. Diagnostics, `--inspect` and the log name your apps and include
window titles, which can contain file names, paths and document names, so read anything
you paste before you post it.

## License

TabPanes is free software: you can redistribute it and/or modify it under the terms of the
[GNU General Public License, version 3](LICENSE) or (at your option) any later version.
It comes with no warranty.
