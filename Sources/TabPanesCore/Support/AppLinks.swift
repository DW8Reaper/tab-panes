import Foundation

/// Every address the app sends someone to, and the one it asks itself.
public enum AppLinks {
    public static let website = URL(string: "https://mangledbits.com/tabpanes/")!
    public static let sourceCode = URL(string: "https://github.com/DW8Reaper/tab-panes")!
    public static let license = URL(string: "https://github.com/DW8Reaper/tab-panes/blob/main/LICENSE")!
    public static let support = URL(string: "https://github.com/DW8Reaper/tab-panes/issues")!
    /// GitHub redirects this to the newest full release's own page.
    public static let latestRelease = URL(string: "https://github.com/DW8Reaper/tab-panes/releases/latest")!
    /// Fetched by `UpdateChecker`. Public, so no account or token is involved.
    public static let latestReleaseAPI = URL(string: "https://api.github.com/repos/DW8Reaper/tab-panes/releases/latest")!
}
