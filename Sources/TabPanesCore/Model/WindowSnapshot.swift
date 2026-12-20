import CoreGraphics
import Foundation

public typealias WindowID = UInt32

/// An AppKit-free description of one window, gathered from the Accessibility
/// API plus `CGWindowListCopyWindowInfo`. Deliberately a value type so the
/// classifier and layout engine can be tested without a live desktop.
///
/// `frame` is in *Accessibility coordinates*: origin top-left of the primary
/// display, y increasing downwards. See `DisplayGeometry` for conversion.
public struct WindowSnapshot: Equatable, Sendable {
    public var windowID: WindowID
    public var pid: pid_t
    public var bundleID: String
    public var appName: String
    public var title: String
    public var role: String
    public var subrole: String
    /// `kCGWindowLayer`. Normal document windows are 0; panels and popups are not.
    public var layer: Int

    /// The layer document windows live on. The one definition — the classifier, the
    /// on-screen list and the safety net all compare against this.
    public static let normalLayer = 0
    public var isNormalLayer: Bool { layer == Self.normalLayer }
    public var frame: CGRect
    public var isResizable: Bool
    public var isFullscreen: Bool
    public var isMinimized: Bool
    /// Whether the window has a fullscreen button at all — enabled or not. Together
    /// with `canMinimize`, what tells a dialog that reports `AXStandardWindow` from a
    /// document window; see `WindowClassifier`. Only read for windows whose subrole
    /// claims to be standard, so true by default.
    public var hasFullScreenButton: Bool
    /// Whether the window has a minimize button that is enabled.
    public var canMinimize: Bool

    public init(
        windowID: WindowID,
        pid: pid_t = 0,
        bundleID: String = "",
        appName: String = "",
        title: String = "",
        role: String = "AXWindow",
        subrole: String = "AXStandardWindow",
        layer: Int = 0,
        frame: CGRect = .zero,
        isResizable: Bool = true,
        isFullscreen: Bool = false,
        isMinimized: Bool = false,
        hasFullScreenButton: Bool = true,
        canMinimize: Bool = true
    ) {
        self.windowID = windowID
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.role = role
        self.subrole = subrole
        self.layer = layer
        self.frame = frame
        self.isResizable = isResizable
        self.isFullscreen = isFullscreen
        self.isMinimized = isMinimized
        self.hasFullScreenButton = hasFullScreenButton
        self.canMinimize = canMinimize
    }

    /// Best-effort durable identity, used to restore column membership across
    /// relaunches where `windowID` is meaningless.
    public var identity: WindowIdentity {
        WindowIdentity(bundleID: bundleID, titleHint: title)
    }
}

/// How a window is remembered in the config file. Window IDs are not stable
/// across launches, so membership is restored by bundle ID with the title as a
/// tie-breaker when an app has several windows.
public struct WindowIdentity: Codable, Hashable, Sendable {
    public var bundleID: String
    public var titleHint: String

    public init(bundleID: String, titleHint: String = "") {
        self.bundleID = bundleID
        self.titleHint = titleHint
    }
}
