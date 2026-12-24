import CoreGraphics
import Foundation

/// Why a window is not being tabbed. Surfaced in the debug inspector so
/// "why isn't this window tabbing?" is answerable without a debugger.
public enum FloatReason: Equatable, Sendable, CustomStringConvertible {
    case nonStandardSubrole(String)
    case nonZeroLayer(Int)
    case notResizable
    case fullscreen
    case minimized
    case excludedApp(String)
    case degenerateSize(CGSize)
    /// One of this app's own windows — Settings, Diagnostics, the Inspector.
    case ownWindow
    /// Claims `AXStandardWindow` but has the title bar of a dialog.
    case dialogTitleBar

    public var description: String {
        switch self {
        case .nonStandardSubrole(let subrole): return "subrole \(subrole.isEmpty ? "(none)" : subrole)"
        case .nonZeroLayer(let layer): return "window layer \(layer)"
        case .notResizable: return "not resizable"
        case .fullscreen: return "fullscreen"
        case .minimized: return "minimized"
        case .excludedApp(let bundleID): return "app excluded (\(bundleID))"
        case .degenerateSize(let size): return "degenerate size \(Int(size.width))×\(Int(size.height))"
        case .ownWindow: return "this app's own window"
        case .dialogTitleBar: return "a dialog's title bar (no fullscreen button, cannot minimize)"
        }
    }
}

public enum WindowClassification: Equatable, Sendable {
    case tabEligible
    case floating(FloatReason)

    public var isTabEligible: Bool { self == .tabEligible }

    public var floatReason: FloatReason? {
        if case .floating(let reason) = self { return reason }
        return nil
    }
}

/// One row of the headers' floating-apps menu: an app, however many windows it has.
public struct FloatingApp: Equatable, Sendable {
    /// The bundle id, or the process for a system helper that reports none — two of those
    /// are not one app.
    public let id: String
    public let bundleID: String
    public let name: String
    public let pid: pid_t

    public static func id(of window: WindowSnapshot) -> String {
        window.bundleID.isEmpty ? "pid \(window.pid)" : window.bundleID
    }
}

/// Decides whether a window participates in tabbing.
///
/// The rule is deliberately conservative: only plain, resizable, standard
/// document windows are tabbed. Everything else — dialogs, sheets, system
/// panels, popovers, tear-offs, anything with an unrecognised subrole — floats
/// untouched. Floating windows are never framed or stacked, which is what makes "popups
/// behave normally" fall out for free, and have a tab only when the user asks for one
/// (`getsFloatingTab`).
public struct WindowClassifier: Sendable {
    /// The smallest window we are willing to take over. Guards against
    /// zero-sized helper windows some apps keep around.
    public static let minimumTabbableSize = CGSize(width: 120, height: 80)

    public var excludedBundleIDs: Set<String>
    /// This app's process. Its windows are never tabbed: framing our own Settings or
    /// Diagnostics window into a pane is never what anyone means.
    ///
    /// A rule of the classifier, not of each caller, because it was a caller's rule
    /// first — written out in three places and missing from the drag path, so dragging
    /// Diagnostics over a pane dropped it in. Nil only in tests.
    public var ownPID: pid_t?
    /// `Configuration.tabFloatingWindows`.
    public var tabsFloatingWindows: Bool

    public init(excludedBundleIDs: Set<String> = [], ownPID: pid_t? = nil, tabsFloatingWindows: Bool = false) {
        self.excludedBundleIDs = excludedBundleIDs
        self.ownPID = ownPID
        self.tabsFloatingWindows = tabsFloatingWindows
    }

    public func classify(_ window: WindowSnapshot) -> WindowClassification {
        if let ownPID, window.pid == ownPID { return .floating(.ownWindow) }
        if excludedBundleIDs.contains(window.bundleID) {
            return .floating(.excludedApp(window.bundleID))
        }
        if window.isMinimized { return .floating(.minimized) }
        if window.isFullscreen { return .floating(.fullscreen) }
        if !window.isNormalLayer { return .floating(.nonZeroLayer(window.layer)) }
        guard window.subrole == Self.standardWindowSubrole else {
            return .floating(.nonStandardSubrole(window.subrole))
        }
        // **The subrole can lie.** IntelliJ reports its *Run/Debug Configurations*
        // dialog as `AXStandardWindow` (measured 2026-12-05 through the Inspector's
        // `ax:` line), so it was tabbed. What its title bar has is a dialog's: no
        // fullscreen button and a disabled minimize. Every document window in that
        // measurement — Calendar, Claude, Finder, Ghostty, Safari, IntelliJ's own
        // project window — has a fullscreen button, and even the project window
        // *blocked* by the dialog keeps its (disabled) one, so it stays in its pane.
        //
        // Both conditions, not either: utility windows such as System Settings and our
        // own Inspector have no fullscreen button but do minimize, and they are not
        // dialogs. Requiring both is the narrowest rule the measurement supports.
        guard window.hasFullScreenButton || window.canMinimize else {
            return .floating(.dialogTitleBar)
        }
        guard window.isResizable else { return .floating(.notResizable) }
        guard window.frame.width >= Self.minimumTabbableSize.width,
              window.frame.height >= Self.minimumTabbableSize.height else {
            return .floating(.degenerateSize(window.frame.size))
        }
        return .tabEligible
    }

    /// Whether a window **already in a pane** keeps its tab.
    ///
    /// A blocked window's AX attributes are not its own. While IntelliJ's *Run/Debug
    /// Configurations* is up, the project window behind it reports `AXDialog` — every
    /// time, confirmed by this hold's own log line (2026-12-05) — and reads as
    /// `AXStandardWindow` again once the dialog closes. Before this hold it was dropped
    /// from its pane with the dialog open: its tab vanished from the header and came
    /// back only after the dialog closed. Reasons that describe the window's *shape* —
    /// subrole, title bar, resizability — are exactly what a modal dialog can flip on
    /// its owner, so a member holds its tab through them. Reasons that describe a real
    /// change of state (closed to the Dock, fullscreen, another layer, an excluded app,
    /// ours, shrunk to nothing) still take it out. A window never tabbed gets no such
    /// benefit: a cmux pane or a real dialog is floated on first sight exactly as before.
    ///
    /// **And only while something could be blocking it** — `appShowsAnotherWindow`: the
    /// same app has another on-screen window outside every pane (the dialog, or a
    /// sheet). Without that the hold had no end, so a window that turned fixed-size for
    /// good would keep its tab, and keep being framed, forever.
    public func keepsMembership(_ classification: WindowClassification, appShowsAnotherWindow: Bool) -> Bool {
        switch classification.floatReason {
        case nil: return true
        case .nonStandardSubrole, .dialogTitleBar, .notResizable: return appShowsAnotherWindow
        case .nonZeroLayer, .fullscreen, .minimized, .excludedApp, .degenerateSize, .ownWindow: return false
        }
    }

    /// Whether the headers' floating-apps button lists a window **that has no tab**: one
    /// the user can lose behind the panes.
    ///
    /// Once a pane's window is raised over it, nothing on screen says such a window is
    /// still open — System Settings, an installer, a dialog. Why it has no tab does not
    /// matter. What does is that it is a real window: panels, popovers and helper windows
    /// are not something to go back to.
    ///
    /// Not asked about a window in a pane, whatever it reads as: IntelliJ's project window
    /// reports `AXDialog` while one of its dialogs is up, and still has its tab.
    public func isListedAsFloating(_ window: WindowSnapshot) -> Bool {
        classify(window) != .floating(.ownWindow)
            && window.isNormalLayer && !window.isMinimized && !window.isFullscreen
            && [Self.standardWindowSubrole, Self.dialogSubrole].contains(window.subrole)
            && window.frame.width >= Self.minimumTabbableSize.width
            && window.frame.height >= Self.minimumTabbableSize.height
    }

    /// Whether this window gets a **floating tab**: a tab like any other, on a window we
    /// never frame. The same windows the floating-apps button lists, so the two agree.
    public func getsFloatingTab(_ window: WindowSnapshot) -> Bool {
        tabsFloatingWindows && !classify(window).isTabEligible && isListedAsFloating(window)
    }

    /// The apps behind the listed ones of `untabbed`, once each, by name.
    public func floatingApps(in untabbed: [WindowSnapshot]) -> [FloatingApp] {
        Dictionary(grouping: untabbed.filter(isListedAsFloating), by: FloatingApp.id(of:))
            .compactMap { id, windows in
                windows.first.map { FloatingApp(id: id, bundleID: $0.bundleID, name: $0.appName, pid: $0.pid) }
            }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    /// `kAXDialogSubrole`.
    static let dialogSubrole = "AXDialog"

    /// `kAXStandardWindowSubrole`, spelled out so this target needs no
    /// ApplicationServices import and stays testable on its own.
    public static let standardWindowSubrole = "AXStandardWindow"
}
