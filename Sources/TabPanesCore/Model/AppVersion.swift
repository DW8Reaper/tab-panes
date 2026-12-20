import Foundation

/// The running build's version, as Diagnostics prints it.
///
/// It comes from the bundle's `Info.plist`, which `scripts/build-app.sh` writes — so a bare
/// `swift build` executable has none, and says so rather than printing an empty field that
/// reads like a broken one.
public enum AppVersion {
    public static func summary(infoDictionary: [String: Any]?) -> String {
        let short = infoDictionary?["CFBundleShortVersionString"] as? String
        let build = infoDictionary?["CFBundleVersion"] as? String
        guard let short, !short.isEmpty else {
            return "unbundled build — no Info.plist, so no version"
        }
        // The two are the same number today; the build is named only once they differ.
        guard let build, !build.isEmpty, build != short else { return short }
        return "\(short) (build \(build))"
    }
}
