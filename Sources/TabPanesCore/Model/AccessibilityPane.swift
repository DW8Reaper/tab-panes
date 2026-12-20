import Foundation

/// Where macOS keeps the Accessibility permission, in the words its own System Settings
/// uses — the one place every message pointing the user there reads it from.
///
/// macOS 27 renamed the pane under Privacy & Security from **Accessibility** to **Device
/// Control and Data Access** (observed 2026-12-06: the pane `openAccessibilitySettings`
/// opens is titled that). Onboarding still named the old one, which sends a user looking
/// for a row that is not there. Earlier systems, back to the macOS 14 we support, keep
/// the old name.
public enum AccessibilityPane {
    /// The pane's own name on the given major version.
    public static func name(macOSMajor major: Int) -> String {
        major >= 27 ? "Device Control and Data Access" : "Accessibility"
    }

    /// `System Settings → Privacy & Security → <pane>`, with `separator` between steps.
    public static func path(macOSMajor major: Int, separator: String = " → ") -> String {
        ["System Settings", "Privacy & Security", name(macOSMajor: major)].joined(separator: separator)
    }

    /// The path on the system this is running on.
    public static func current(separator: String = " → ") -> String {
        path(macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, separator: separator)
    }

    /// Whether turning the app on is followed by macOS 27.3's two confirmations: *Choose
    /// Apps … to Control* (answer **Override System Protections**, since we arrange every
    /// app's windows, including apps opened later) and the review of everything the
    /// permission allows (answer **Allow System & App Protection Override**). Observed
    /// 2026-12-19 on 27.3.
    public static func asksForOverride(macOSMajor major: Int, minor: Int) -> Bool {
        major > 27 || (major == 27 && minor >= 3)
    }

    /// What onboarding says beyond "turn it on", one line per step, on the given version.
    ///
    /// The remove-and-add-again step is for every version: a macOS update can leave the
    /// app listed and switched on while TCC no longer honours the grant (observed going to
    /// 27.3, with a Developer ID signed, notarized build), and toggling the switch does not
    /// clear it. Only removing the entry and adding the app again does.
    public static func grantHints(macOSMajor major: Int, minor: Int) -> [String] {
        var hints: [String] = []
        if asksForOverride(macOSMajor: major, minor: minor) {
            hints.append("When macOS asks, choose Override System Protections, "
                + "then Allow System & App Protection Override.")
        }
        hints.append("Already on, but still not working? Select TabPanes in that list, "
            + "remove it with −, then add it again with +.")
        return hints
    }

    /// The hints on the system this is running on.
    public static func currentGrantHints() -> [String] {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return grantHints(macOSMajor: version.majorVersion, minor: version.minorVersion)
    }
}
