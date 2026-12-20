import Foundation

/// How a window is named to the user, in one place.
///
/// There were three copies of this rule and they disagreed: the status menu built
/// `"\(app) — \(title)"` *after* substituting the app name for an empty title, so an
/// untitled window read "Foo — Foo" there while the palette said "Foo".
public enum WindowNaming {
    /// Where only one name fits — a tab. The title says which window; the app is
    /// already implied by the icon beside it.
    public static func shortTitle(title: String, appName: String) -> String {
        title.isEmpty ? appName : title
    }

    /// Where the window is named on its own, with no icon to say which app it is —
    /// a menu item, the palette's header. Never repeats the app name.
    public static func qualifiedTitle(title: String, appName: String) -> String {
        title.isEmpty || title == appName ? appName : "\(appName) — \(title)"
    }
}

public extension WindowNaming {
    /// `#1373 cmux` — the shape of every window in the log. An id alone cannot be
    /// recognised, a name alone cannot be correlated with `--inspect`. Just `#1373`
    /// when the window is no longer known.
    static func label(id: WindowID, appName: String?) -> String {
        appName.map { "#\(id) \($0)" } ?? "#\(id)"
    }
}

public extension WindowSnapshot {
    var label: String { WindowNaming.label(id: windowID, appName: appName) }
    var shortTitle: String { WindowNaming.shortTitle(title: title, appName: appName) }
    var qualifiedTitle: String { WindowNaming.qualifiedTitle(title: title, appName: appName) }
}
