import AppKit
import TabPanesCore

struct DisplayInfo: Equatable {
    let displayID: CGDirectDisplayID
    /// Stable across reconnects — what config is keyed on.
    let uuid: String
    let name: String
    /// Full display bounds in AX coordinates.
    let frame: CGRect
    /// Usable area in AX coordinates: menu bar and Dock already excluded.
    let visibleFrame: CGRect
    let isMain: Bool
}

/// Tracks attached displays and their UUIDs, and maps between AppKit screens,
/// CoreGraphics display IDs and the display identifiers SkyLight reports.
final class DisplayRegistry {
    private(set) var displays: [DisplayInfo] = []
    /// Called after the display set changes (hot-plug, resolution change).
    var onChange: (() -> Void)?

    init() {
        refresh()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func screenParametersChanged() {
        let previous = displays
        refresh()
        guard displays != previous else { return }
        appLog(Log.platform, "platform", "displays changed: \(displays.map(\.name).joined(separator: ", "))")
        onChange?()
    }

    func refresh() {
        displays = NSScreen.screens.compactMap { screen in
            guard let displayID = screen.displayID else { return nil }
            guard let uuid = Self.uuidString(for: displayID) else { return nil }
            return DisplayInfo(
                displayID: displayID,
                uuid: uuid,
                name: screen.localizedName,
                frame: DisplayGeometry.axRect(fromAppKit: screen.frame),
                visibleFrame: DisplayGeometry.axRect(fromAppKit: screen.visibleFrame),
                isMain: screen.frame.origin == .zero
            )
        }
    }

    var main: DisplayInfo? { displays.first { $0.isMain } ?? displays.first }

    func display(uuid: String) -> DisplayInfo? {
        displays.first { $0.uuid == uuid }
    }

    /// Resolves a SkyLight "Display Identifier", which is a display UUID on
    /// current systems but has historically been the literal string "Main".
    func display(skyLightIdentifier identifier: String) -> DisplayInfo? {
        if identifier == "Main" { return main }
        return display(uuid: identifier)
    }

    /// The SkyLight identifier to use for a display — UUID, which is what
    /// `CGSManagedDisplaySetCurrentSpace` expects.
    func skyLightIdentifier(for display: DisplayInfo) -> String { display.uuid }

    func display(containing pointAX: CGPoint) -> DisplayInfo? {
        displays.first { $0.frame.contains(pointAX) } ?? main
    }

    /// Which display a window belongs to: whichever contains most of it, so a
    /// window straddling a bezel is assigned consistently.
    func display(for windowFrameAX: CGRect) -> DisplayInfo? {
        let best = displays.max { lhs, rhs in
            lhs.frame.intersection(windowFrameAX).area < rhs.frame.intersection(windowFrameAX).area
        }
        if let best, best.frame.intersects(windowFrameAX) { return best }
        return display(containing: windowFrameAX.center)
    }

    static func uuidString(for displayID: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            // Some virtual and mirrored displays have no UUID; fall back to the
            // display ID so config still has something to key on this session.
            return "display-\(displayID)"
        }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
