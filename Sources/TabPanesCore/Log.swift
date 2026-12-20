import Foundation
import os

/// Unified logging channels. `log stream --predicate 'subsystem == "com.mangledbits.tabpanes"'`
/// gives a live trace, which matters because most of this app's behaviour can
/// only be observed by driving the real desktop.
public enum Log {
    public static let subsystem = "com.mangledbits.tabpanes"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let platform = Logger(subsystem: subsystem, category: "platform")
    public static let windows = Logger(subsystem: subsystem, category: "windows")
    public static let spaces = Logger(subsystem: subsystem, category: "spaces")
    public static let layout = Logger(subsystem: subsystem, category: "layout")
    public static let ui = Logger(subsystem: subsystem, category: "ui")

    /// A rolling in-memory tail, mirrored into the diagnostics panel so a user
    /// can report what happened without reaching for Console.app.
    public static let recent = RecentLog()
}

public final class RecentLog: @unchecked Sendable {
    public struct Entry: Sendable {
        public let date: Date
        public let category: String
        public let message: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let limit = 500

    public func append(_ category: String, _ message: String) {
        lock.lock()
        entries.append(Entry(date: Date(), category: category, message: message))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        lock.unlock()
    }

    public func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    /// Width of the `[category]` column, brackets included.
    ///
    /// A fixed column, not `[\(category)]`: the diagnostics panel is monospaced, and
    /// with the tag varying between `[app]` and `[platform]` every message started at a
    /// different column, which is what makes a wall of log lines hard to read down.
    /// Sized to the longest category (`platform`) plus its brackets, and `padding`
    /// truncates as well as pads — so a new category longer than this is *cut*, and the
    /// number has to grow with it.
    static let categoryColumn = 10

    public var formatted: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return snapshot().map { entry in
            let tag = "[\(entry.category)]".padding(
                toLength: Self.categoryColumn,
                withPad: " ",
                startingAt: 0
            )
            return "\(formatter.string(from: entry.date))  \(tag)  \(entry.message)"
        }.joined(separator: "\n")
    }
}

/// Convenience that both logs to the system and keeps the in-app tail fed.
public func appLog(_ logger: Logger, _ category: String, _ message: String) {
    logger.info("\(message, privacy: .public)")
    Log.recent.append(category, message)
}
