import AppKit

// A menu-bar agent: no Dock icon, no main window. `LSUIElement` in the bundle's
// Info.plist does this properly; the explicit policy call covers running the
// binary directly during development.
let application = NSApplication.shared
let delegate = AppDelegate()

// Headless report of what resolved and what did not, for checking after an OS
// update without launching the UI.
if CommandLine.arguments.contains("--diagnostics") {
    delegate.runHeadlessDiagnostics()
    exit(0)
}

// Read-only dump of the live window model. Needs Accessibility permission but
// mutates nothing.
if CommandLine.arguments.contains("--inspect") {
    delegate.runHeadlessInspection()
    exit(0)
}

application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
