import AppKit
import ApplicationServices
import TabPanesCore

/// Thin, typed wrapper over the Accessibility API.
///
/// Everything this app does to other applications' windows goes through here —
/// there is no other mutation path — so the AX-hostile-app workarounds live in
/// one place.
package enum AXBridge {
    // MARK: - Permission

    package static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Triggers the system prompt. Only call in response to the user asking for
    /// it: macOS shows the prompt once per app version and then stays silent.
    package static func requestTrust() {
        // The key's documented value, spelled out: `kAXTrustedCheckOptionPrompt` is
        // imported as a mutable C global, which Swift 6 rightly refuses to read
        // without isolation.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Gets this app into the Accessibility list **without** the system's prompt, so the
    /// user finds a switch to turn on rather than having to add the app with `+`.
    ///
    /// The prompt was what onboarding used for this, and it was the wrong tool: its only
    /// button opens the same System Settings pane onboarding was opening anyway, and as
    /// an ordinary window it came up *behind* onboarding (`PanelLevel.onboarding` is
    /// above `.floating`), so the user met two routes to one switch, one of them hidden.
    /// TCC lists an app once it has asked for access; an actual AX request against
    /// another process is that ask, without a dialog. Untrusted, it simply fails.
    package static func registerForTrust() {
        let options = ["AXTrustedCheckOptionPrompt": false] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        var value: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), "AXFocusedApplication" as CFString, &value)
    }

    package static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - Attribute reads

    package static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    package static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    package static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        copyAttribute(element, attribute) as? Bool
    }

    package static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        copyAttribute(element, attribute) as? [AXUIElement] ?? []
    }

    package static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copyAttribute(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    package static func point(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        guard let value = copyAttribute(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    package static func size(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        guard let value = copyAttribute(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    /// Window frame in AX coordinates (top-left origin, y down).
    /// The two title-bar facts that tell a dialog from a document window when the
    /// subrole does not — see `WindowClassifier`.
    package static func titleBarButtons(of window: AXUIElement) -> (hasFullScreen: Bool, canMinimize: Bool) {
        let minimize = element(window, kAXMinimizeButtonAttribute as String)
        return (
            hasFullScreen: element(window, "AXFullScreenButton") != nil,
            canMinimize: minimize.map { bool($0, kAXEnabledAttribute as String) ?? true } ?? false
        )
    }

    package static func frame(of window: AXUIElement) -> CGRect? {
        guard let origin = point(window, kAXPositionAttribute as String),
              let size = size(window, kAXSizeAttribute as String) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    package static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    // MARK: - Attribute writes

    @discardableResult
    package static func set(_ element: AXUIElement, _ attribute: String, _ point: CGPoint) -> AXError {
        var value = point
        guard let axValue = AXValueCreate(.cgPoint, &value) else { return .failure }
        return AXUIElementSetAttributeValue(element, attribute as CFString, axValue)
    }

    @discardableResult
    package static func set(_ element: AXUIElement, _ attribute: String, _ size: CGSize) -> AXError {
        var value = size
        guard let axValue = AXValueCreate(.cgSize, &value) else { return .failure }
        return AXUIElementSetAttributeValue(element, attribute as CFString, axValue)
    }

    @discardableResult
    package static func set(_ element: AXUIElement, _ attribute: String, _ flag: Bool) -> AXError {
        AXUIElementSetAttributeValue(element, attribute as CFString, flag ? kCFBooleanTrue : kCFBooleanFalse)
    }

    @discardableResult
    package static func perform(_ element: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }

    // MARK: - Window identity

    /// `_AXUIElementGetWindow` is the only bridge from `AXUIElement` to
    /// `CGWindowID`. Private, so resolved at runtime; without it the app cannot
    /// correlate AX windows with the window server and degrades to read-only.
    private static let getWindowID: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
        PrivateSymbols.resolve(
            "_AXUIElementGetWindow",
            in: "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/Versions/A/HIServices",
            as: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self
        )
    }()

    package static var canMapWindowIDs: Bool { getWindowID != nil }

    package static func windowID(of element: AXUIElement) -> WindowID? {
        guard let getWindowID else { return nil }
        var identifier = CGWindowID(0)
        guard getWindowID(element, &identifier) == .success, identifier != 0 else { return nil }
        return identifier
    }

    /// Which process an element belongs to. Public AX, no private symbol.
    ///
    /// Needed where a window id is not available: a custom title bar's plain
    /// `AXGroup` frequently has no `kAXWindowAttribute` at all, and "same
    /// application" is then the only identity check left — see
    /// `WindowSpaceMover.safeGrabPoint`.
    package static func pid(of element: AXUIElement) -> pid_t? {
        var pid = pid_t(0)
        guard AXUIElementGetPid(element, &pid) == .success, pid != 0 else { return nil }
        return pid
    }

    // MARK: - Applications

    package static func applicationElement(pid: pid_t) -> AXUIElement {
        AXUIElementCreateApplication(pid)
    }

    /// The windows of an app, filtered to those we can identify.
    package static func windows(ofApplication pid: pid_t) -> [(element: AXUIElement, windowID: WindowID)] {
        let app = applicationElement(pid: pid)
        return elements(app, kAXWindowsAttribute as String).compactMap { element in
            guard let identifier = windowID(of: element) else { return nil }
            return (element, identifier)
        }
    }

    /// Raise a window **without moving it**: this is the whole tab-switch
    /// mechanism. AX raise reorders within the owning app; activation brings
    /// that app forward. Neither changes geometry.
    package static func raise(_ window: AXUIElement, pid: pid_t) {
        perform(window, kAXRaiseAction as String)
        set(window, kAXMainAttribute as String, true)
        set(window, kAXFocusedAttribute as String, true)
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    /// Press the window's close button: the same code path as clicking the red
    /// traffic-light dot, so the app runs its own close handling — save sheets
    /// and all — instead of being killed.
    ///
    /// `false` means the window exposes no usable button and the caller must
    /// decide what to do instead. The enabled check is not decoration: a
    /// disabled close button presses to nothing, and without it that reads as
    /// success and the fallback never runs.
    package static func close(_ window: AXUIElement) -> Bool {
        guard let button = element(window, kAXCloseButtonAttribute as String) else { return false }
        guard bool(button, kAXEnabledAttribute as String) != false else { return false }
        return perform(button, kAXPressAction as String) == .success
    }

    /// Whatever UI element is under a screen point, across all applications.
    ///
    /// Used to check a point before pressing the mouse there. Asking the app what
    /// is under the pointer is the difference between "the title bar, probably" and
    /// knowing: in a browser the top strip is a row of tabs, and pressing on one
    /// would tear it out into a new window instead of moving the window.
    package static func element(atPointAX point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        // Created per call rather than cached: an `AXUIElement` is not `Sendable`, so a
        // cached one is global mutable state to Swift 6, and creating the system-wide
        // element is a constant constructor, not a lookup.
        let result = AXUIElementCopyElementAtPosition(
            AXUIElementCreateSystemWide(),
            Float(point.x),
            Float(point.y),
            &element
        )
        return result == .success ? element : nil
    }
}
