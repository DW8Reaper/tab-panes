import AppKit
import TabPanesCore
import TabPanesPlatform

/// One Space as macOS sees it.
struct SpaceInfo: Equatable {
    /// SkyLight's managed space id — what `CGSManagedDisplaySetCurrentSpace` takes.
    let managedSpaceID: UInt64
    /// Stable across reboots; what config is keyed on.
    let uuid: String
    /// 0 = user space, 4 = fullscreen/tiled app space.
    let type: Int

    var isFullscreen: Bool { type != 0 }
}

struct DisplaySpaces: Equatable {
    /// Display UUID string, or "Main" on some OS versions.
    let displayIdentifier: String
    let currentSpaceUUID: String
    let currentSpaceID: UInt64
    let spaces: [SpaceInfo]

    var currentSpace: SpaceInfo? { spaces.first { $0.uuid == currentSpaceUUID } }
    var userSpaces: [SpaceInfo] { spaces.filter { !$0.isFullscreen } }
}

/// Access to the private SkyLight (formerly CoreGraphics Services) space APIs.
///
/// These are read-only enumeration plus one setter, all callable from an
/// ordinary sandbox-free user process with SIP fully enabled — no injection, no
/// scripting addition, no reduced security. They are a *stability* risk only:
/// every symbol is resolved with `dlsym` at launch and every call site has a
/// fallback, so a missing symbol degrades behaviour instead of crashing.
final class SkyLightBridge {
    static let shared = SkyLightBridge()

    private static let framework = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight"

    private typealias MainConnectionIDFn = @convention(c) () -> Int32
    private typealias CopyManagedDisplaySpacesFn = @convention(c) (Int32) -> CFArray?
    private typealias CopyActiveMenuBarDisplayFn = @convention(c) (Int32) -> CFString?

    private let mainConnectionIDFn: MainConnectionIDFn?
    private let copyManagedDisplaySpacesFn: CopyManagedDisplaySpacesFn?
    private let copyActiveMenuBarDisplayFn: CopyActiveMenuBarDisplayFn?

    private init() {
        mainConnectionIDFn = PrivateSymbols.resolve("CGSMainConnectionID", in: Self.framework, as: MainConnectionIDFn.self)
        copyManagedDisplaySpacesFn = PrivateSymbols.resolve("CGSCopyManagedDisplaySpaces", in: Self.framework, as: CopyManagedDisplaySpacesFn.self)
        copyActiveMenuBarDisplayFn = PrivateSymbols.resolve("CGSCopyActiveMenuBarDisplayIdentifier", in: Self.framework, as: CopyActiveMenuBarDisplayFn.self)
    }

    // MARK: - Capability flags
    //
    // The app must remain fully usable in tabbed mode with *all* of these
    // unavailable. Only space switching and per-space config identity degrade.

    var canEnumerateSpaces: Bool { mainConnectionIDFn != nil && copyManagedDisplaySpacesFn != nil }

    private var connectionID: Int32? { mainConnectionIDFn?() }

    // MARK: - Reads

    /// Per-display space lists. Returns an empty array if the symbol is missing.
    func managedDisplaySpaces() -> [DisplaySpaces] {
        guard let connectionID, let raw = copyManagedDisplaySpacesFn?(connectionID) as? [[String: Any]] else { return [] }
        return raw.compactMap { entry in
            guard let identifier = entry["Display Identifier"] as? String else { return nil }
            let spaceDictionaries = entry["Spaces"] as? [[String: Any]] ?? []
            let spaces = spaceDictionaries.compactMap(Self.parseSpace)
            let current = (entry["Current Space"] as? [String: Any]).flatMap(Self.parseSpace)
            return DisplaySpaces(
                displayIdentifier: identifier,
                currentSpaceUUID: current?.uuid ?? spaces.first?.uuid ?? "",
                currentSpaceID: current?.managedSpaceID ?? 0,
                spaces: spaces
            )
        }
    }

    /// Display identifier that currently owns the menu bar, i.e. the display
    /// keyboard-driven actions should target.
    func activeMenuBarDisplayIdentifier() -> String? {
        guard let connectionID else { return nil }
        return copyActiveMenuBarDisplayFn?(connectionID) as String?
    }

    // MARK: - No write path, deliberately
    //
    // `CGSManagedDisplaySetCurrentSpace` used to live here and was the primary
    // space-switching strategy. It is gone because it does not switch spaces: it
    // writes the CGS current-space field without asking the window server to move,
    // so the display keeps compositing the old space while every CGS reader — us
    // included — believes it is on the new one. macOS's own switching then refuses
    // to act, because it too thinks it is already there, and the user has to reach
    // for Mission Control to get unstuck. Measured across all call orderings,
    // including the CGSShowSpaces/CGSHideSpaces pairing. See `SpaceSwitcher`.
    //
    // Do not reintroduce it. Switching goes through the OS's own Mission Control
    // shortcut, which is the only thing that performs a real transition from a
    // normal user process with SIP enabled.

    private static func parseSpace(_ dictionary: [String: Any]) -> SpaceInfo? {
        // "ManagedSpaceID" is what the setter wants; "id64" is the same value on
        // current systems but has been the only key present on some releases.
        let managedID = (dictionary["ManagedSpaceID"] as? NSNumber)?.uint64Value
            ?? (dictionary["id64"] as? NSNumber)?.uint64Value
            ?? 0
        let type = (dictionary["type"] as? NSNumber)?.intValue ?? 0
        let reportedUUID = dictionary["uuid"] as? String ?? ""
        // Observed on macOS 26: some long-lived spaces report an empty uuid.
        // Falling back to the managed id keeps every space's config key distinct;
        // without this, two such spaces would share one entry and overwrite each
        // other's layout.
        let uuid = reportedUUID.isEmpty ? "space-id-\(managedID)" : reportedUUID
        guard managedID != 0 || !reportedUUID.isEmpty else { return nil }
        return SpaceInfo(managedSpaceID: managedID, uuid: uuid, type: type)
    }
}

/// Coordinate conversion between AppKit (bottom-left origin, y up) and
/// Accessibility / CoreGraphics (top-left origin of the primary display, y down).
///
/// Getting this wrong is the classic multi-display window-manager bug, so it
/// lives in exactly one place and everything else uses it.
enum DisplayGeometry {
    /// The primary display's height — the constant that flips y.
    static var flipHeight: CGFloat {
        // The primary display is the one whose AppKit frame origin is (0,0).
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.main?.frame.height ?? 0
    }

    static func axRect(fromAppKit rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: flipHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func appKitRect(fromAX rect: CGRect) -> CGRect {
        // The transform is its own inverse.
        CGRect(x: rect.minX, y: flipHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// An AX rect in the content coordinates of a window whose AppKit frame is
    /// `windowFrame` — how a panel spanning several panes draws each one.
    static func local(_ rectAX: CGRect, in windowFrame: CGRect) -> CGRect {
        appKitRect(fromAX: rectAX).offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY)
    }

    static func axPoint(fromAppKit point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: flipHeight - point.y)
    }

    static func appKitPoint(fromAX point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: flipHeight - point.y)
    }

    /// Mouse location in AX coordinates. `NSEvent.mouseLocation` is AppKit
    /// coordinates; `CGEvent` locations are already AX coordinates.
    static var mouseLocationAX: CGPoint {
        axPoint(fromAppKit: NSEvent.mouseLocation)
    }
}
