import Foundation

/// A release number, `0.4.0` or `v0.4.0`, ordered by number rather than as text — as text,
/// `0.10.0` sorts before `0.9.0`.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    private let parts: [Int]

    /// Nil for anything but plain dotted numbers, so an unexpected tag never announces
    /// itself as an update.
    public init?(_ text: String) {
        let digits = text.hasPrefix("v") ? text.dropFirst() : text[...]
        let fields = digits.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = fields.compactMap { field in
            field.allSatisfy { $0.isASCII && $0.isNumber } ? Int(field) : nil
        }
        guard numbers.count == fields.count else { return nil }
        parts = numbers
    }

    /// The version in GitHub's reply about one release. Only the tag is read: the address we
    /// open is our own (`AppLinks.latestRelease`), never one from the reply.
    public init?(gitHubRelease data: Data) {
        struct Release: Decodable { let tag_name: String }
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { return nil }
        self.init(release.tag_name)
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }

    public static func < (left: ReleaseVersion, right: ReleaseVersion) -> Bool {
        left.significant.lexicographicallyPrecedes(right.significant)
    }

    public static func == (left: ReleaseVersion, right: ReleaseVersion) -> Bool {
        left.significant == right.significant
    }

    /// Without trailing zeros, so `1.2` and `1.2.0` are one version.
    private var significant: ArraySlice<Int> {
        parts[..<((parts.lastIndex { $0 != 0 } ?? -1) + 1)]
    }
}
