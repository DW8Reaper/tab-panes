# Why TabPanes isn't on the Mac App Store

We get asked this a lot, and it's a fair question: the Mac App Store makes
installing and updating easy, and it carries Apple's stamp of approval. We would
like to be there. But the App Store's rules would stop the app from doing the very
thing it exists to do. This page explains why, and what we do instead to make sure
the copy you download is safe.

## What the app has to do

TabPanes adds tiled panes and tab bars to your **Mission Control
desktops** (Spaces). Each desktop can have its own layout or none at all. To make
that work, the app has to answer three questions all the time:

1. **Which desktop am I on, and which desktops exist?** Otherwise it can't tell
   which layout belongs where, or keep a desktop you left untouched alone.
2. **Which window is which?** Windows in a pane are stacked in exactly the same
   spot, so it needs a reliable way to tell them apart.
3. **What keyboard shortcuts have you set for switching desktops?** The app
   switches desktops and moves windows between them by using macOS's own Mission
   Control shortcuts, so it has to know which keys you've chosen.

## Why the App Store rules this out

Every App Store app must run inside Apple's **App Sandbox** and may use only
Apple's **public, documented interfaces**. For most apps that costs nothing. For a
window manager built on Spaces, it removes the foundation:

- **macOS has no public way to list your desktops or tell which one is showing.**
  The only way to get this information is through interfaces macOS uses
  internally. App Review rejects any app that uses them. Without them the app
  can't tell your desktops apart, and per-desktop layouts can't exist.
- **macOS has no public way to reliably identify another app's window.** We use
  an internal interface to match each window exactly. Without it, two windows
  stacked in the same pane would often be impossible to tell apart.
- **A sandboxed app can't read your Mission Control shortcut settings.** Those
  settings live in macOS's own preferences, which the sandbox walls off. The
  exception that would allow it is one App Review routinely refuses. Without it,
  switching desktops and moving windows between them stops working.

We could build a version that fits these rules, but it would be a different and
much weaker app: no layouts per desktop, and guesswork about which window is
which. We would rather ship the app that works.

We're not alone in this. Most advanced window managers for the Mac are distributed
outside the App Store for exactly these reasons.

## How we keep you safe instead

Downloading from outside the App Store doesn't mean downloading something Apple
hasn't checked:

- **Signed with our Apple Developer ID.** macOS verifies that the app comes from
  us and hasn't been modified since we built it.
- **Notarized by Apple.** Each release is submitted to Apple, which scans it for
  malicious software before it can open on your Mac. That's why it opens without
  a Gatekeeper warning.
- **One permission: Accessibility.** The app needs it to arrange and switch between
  windows. It never asks for Screen Recording, so it can't see what's in your
  windows.
- **Your Mac's security stays on.** No need to disable System Integrity Protection,
  no code injected into other apps, no administrator password, no helper tools
  installed behind your back.
- **It only reads from those internal interfaces.** It uses them to *look up* your
  desktops and windows, never to change how macOS behaves. To switch desktops it
  presses macOS's own shortcuts, exactly as you would.
- **Built to survive macOS updates.** If a future macOS removes one of those
  internal interfaces, the app falls back to safer behaviour instead of crashing,
  and its Diagnostics window tells you what's missing.
- **One network request, and you can turn it off.** When it starts, once a day, and
  when you turn the check on, the app asks GitHub whether there is a newer release. It sends nothing about you or your
  Mac, and downloads nothing. Your layouts and settings stay on your Mac.
- **Open source.** Every line is published under the GNU GPL v3, so anyone can check
  the claims above for themselves.

## In short

The App Store's rules exist for good reasons, and for most apps they're the right
ones. A window manager that works with your real Mission Control desktops needs
information macOS keeps to itself, so we distribute the app directly, signed and
notarized by Apple, with its source open for anyone to read.

If you have questions about any of this, we're happy to answer them.
