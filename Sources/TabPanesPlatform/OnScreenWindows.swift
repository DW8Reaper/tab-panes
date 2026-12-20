import CoreGraphics
import TabPanesCore

/// One entry of the window server's on-screen list.
package struct OnScreenWindow: Equatable {
    package let windowID: WindowID
    package let pid: pid_t
    package let bounds: CGRect
    package let layer: Int

    package init(windowID: WindowID, pid: pid_t, bounds: CGRect, layer: Int) {
        self.windowID = windowID
        self.pid = pid
        self.bounds = bounds
        self.layer = layer
    }

    /// A document window rather than a panel, menu or the Dock — see
    /// `WindowSnapshot.normalLayer`.
    package var isNormal: Bool { layer == WindowSnapshot.normalLayer }
}

/// The window server's on-screen list — the one query every part of the app and the
/// spike reads, instead of each parsing `CGWindowListCopyWindowInfo` itself.
///
/// **Per space**: `.optionOnScreenOnly` lists only the current space's windows, so a
/// window missing from it is on another desktop, not closed. Ids, owner, bounds and
/// layer need no Screen Recording; only window *names* do, and they are never read.
package enum OnScreenWindows {
    /// Every on-screen window, front to back.
    package static func all() -> [OnScreenWindow] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return info.compactMap { entry in
            guard let number = entry[kCGWindowNumber as String] as? WindowID,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int else { return nil }
            var bounds = CGRect.zero
            if let boundsDictionary = entry[kCGWindowBounds as String] as? [String: Any] {
                bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary) ?? .zero
            }
            return OnScreenWindow(windowID: number, pid: pid, bounds: bounds, layer: layer)
        }
    }

    /// Normal windows only, front to back — the z-order raises are verified against.
    package static func normal() -> [OnScreenWindow] { all().filter(\.isNormal) }
}
