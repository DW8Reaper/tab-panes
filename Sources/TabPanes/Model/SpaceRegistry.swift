import AppKit
import TabPanesCore

/// Knows which Spaces exist, which one is current on each display, and what
/// their durable keys are.
///
/// Degradation: with SkyLight unavailable, this reports one synthetic space per
/// display (`degradedSpaceUUID`). Tabbing still works — but every space on a
/// display then shares one configuration, because there is no public way to
/// tell Spaces apart.
final class SpaceRegistry {
    static let degradedSpaceUUID = "current-space-unknown"

    private let displays: DisplayRegistry
    private let skyLight: SkyLightBridge

    private(set) var displaySpaces: [DisplaySpaces] = []

    /// Fires when the active space changes on any display.
    var onActiveSpaceChanged: (() -> Void)?

    var isDegraded: Bool { !skyLight.canEnumerateSpaces }

    init(displays: DisplayRegistry, skyLight: SkyLightBridge = .shared) {
        self.displays = displays
        self.skyLight = skyLight
        refresh()
        // Public notification — no private API needed to know a switch happened.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
    }

    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }

    @objc private func activeSpaceDidChange() {
        refresh()
        appLog(Log.spaces, "spaces", "active space changed → \(currentKeys.map(\.description).joined(separator: ", "))")
        onActiveSpaceChanged?()
    }

    func refresh() {
        displaySpaces = skyLight.managedDisplaySpaces()
    }

    // MARK: - Queries

    func spaces(onDisplay display: DisplayInfo) -> [SpaceInfo] {
        entry(for: display)?.spaces ?? []
    }

    func currentSpace(onDisplay display: DisplayInfo) -> SpaceInfo? {
        entry(for: display)?.currentSpace
    }

    /// The config key for whatever is currently showing on `display`.
    func currentKey(onDisplay display: DisplayInfo) -> SpaceKey {
        SpaceKey(
            displayUUID: display.uuid,
            spaceUUID: currentSpace(onDisplay: display)?.uuid ?? Self.degradedSpaceUUID
        )
    }

    var currentKeys: [SpaceKey] {
        displays.displays.map { currentKey(onDisplay: $0) }
    }

    /// Fullscreen spaces are left entirely alone — no framing, no tab bars.
    func currentSpaceIsFullscreen(onDisplay display: DisplayInfo) -> Bool {
        currentSpace(onDisplay: display)?.isFullscreen ?? false
    }

    /// 1-based index of the current space among the display's user spaces,
    /// matching how Mission Control numbers desktops.
    func currentUserSpaceIndex(onDisplay display: DisplayInfo) -> Int? {
        guard let entry = entry(for: display) else { return nil }
        guard let index = entry.userSpaces.firstIndex(where: { $0.uuid == entry.currentSpaceUUID }) else { return nil }
        return index + 1
    }

    /// The 1-based desktop number of the space `key` names, if it is one of `display`'s
    /// user spaces — the inverse of `userSpace(atIndex:onDisplay:)`.
    func userSpaceIndex(of key: SpaceKey, onDisplay display: DisplayInfo) -> Int? {
        guard key.displayUUID == display.uuid,
              let index = entry(for: display)?.userSpaces.firstIndex(where: { $0.uuid == key.spaceUUID }) else { return nil }
        return index + 1
    }

    func userSpace(atIndex index: Int, onDisplay display: DisplayInfo) -> SpaceInfo? {
        let spaces = entry(for: display)?.userSpaces ?? []
        guard index >= 1, index <= spaces.count else { return nil }
        return spaces[index - 1]
    }

    func userSpaceCount(onDisplay display: DisplayInfo) -> Int {
        entry(for: display)?.userSpaces.count ?? 0
    }

    /// The display that owns the menu bar, which is the one keyboard actions
    /// should act on. Falls back to the display under the pointer.
    var activeDisplay: DisplayInfo? {
        if let identifier = skyLight.activeMenuBarDisplayIdentifier(),
           let display = displays.display(skyLightIdentifier: identifier) {
            return display
        }
        return displays.display(containing: DisplayGeometry.mouseLocationAX)
    }

    /// How `activeDisplay` resolved, for Diagnostics.
    ///
    /// The status icon follows `activeDisplay`, and it is **known to report the wrong
    /// desktop on a multi-display setup** (see the spec). This is the first thing to
    /// check: whether the private symbol answers at all, and whether its answer
    /// actually changes as focus moves between displays. Open Diagnostics on one
    /// display, focus a window on another, and reopen it — if this line does not
    /// change, the symbol is the problem and no amount of observing notifications will
    /// help.
    var activeDisplayResolution: String {
        guard let identifier = skyLight.activeMenuBarDisplayIdentifier() else {
            let pointer = displays.display(containing: DisplayGeometry.mouseLocationAX)
            return "CGSCopyActiveMenuBarDisplayIdentifier answered nothing"
                + " — fell back to the pointer (\(pointer?.name ?? "no display"))"
        }
        guard let display = displays.display(skyLightIdentifier: identifier) else {
            let pointer = displays.display(containing: DisplayGeometry.mouseLocationAX)
            return "identifier \(identifier) matches no known display"
                + " — fell back to the pointer (\(pointer?.name ?? "no display"))"
        }
        return "\(display.name) (identifier \(identifier))"
    }

    private func entry(for display: DisplayInfo) -> DisplaySpaces? {
        displaySpaces.first { $0.displayIdentifier == display.uuid }
            ?? displaySpaces.first { displays.display(skyLightIdentifier: $0.displayIdentifier)?.uuid == display.uuid }
    }
}
