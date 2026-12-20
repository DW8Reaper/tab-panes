import Foundation

/// Whether the running copy of the app may register itself to open at login.
///
/// `SMAppService.mainApp` registers **whichever bundle calls it**. Left unchecked, ticking
/// the box in a `dist/` or debug build would make *that* copy the one macOS launches at
/// login — the trap `build-app.sh --install` already exists to prevent: the installed
/// copy is the one granted Accessibility, and a debug build there is a slower app that
/// looks exactly like the real one. So only a bundle in an Applications folder qualifies,
/// `/Applications` or the user's own `~/Applications`.
public enum LoginItemEligibility {
    /// Why this copy cannot open at login, or nil when it can.
    public static func refusal(bundlePath: String, homeDirectory: String) -> String? {
        let bundle = URL(fileURLWithPath: bundlePath).standardizedFileURL
        guard bundle.pathExtension == "app" else {
            return "Only the installed app can open at login — this is not running from an app bundle."
        }
        let folders = ["/Applications", homeDirectory + "/Applications"]
            .map { URL(fileURLWithPath: $0).standardizedFileURL.pathComponents }
        let components = bundle.pathComponents
        // Compared by component, not string prefix: `/ApplicationsOld` is not
        // `/Applications`.
        let installed = folders.contains { folder in
            components.count > folder.count && Array(components.prefix(folder.count)) == folder
        }
        guard installed else {
            return "Only a copy in /Applications or ~/Applications can open at login — install "
                + "it with `scripts/build-app.sh --install`."
        }
        return nil
    }
}
