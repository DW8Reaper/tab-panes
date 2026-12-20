import Foundation

/// Bridges persisted pane membership (durable `WindowIdentity` values) and the
/// live model (ephemeral `WindowID`s).
///
/// Restore is explicitly best-effort: window IDs change every launch and an app
/// may come back with a different set of windows. The rule is exact
/// bundle-ID + title match first, then bundle ID alone, each live window
/// consumed at most once. Anything left over is treated as a new window.
public enum MembershipRestore {
    public static func stacks(
        from persisted: [PaneID: [WindowIdentity]],
        tree: PaneNode,
        live: [WindowSnapshot]
    ) -> ColumnStacks {
        var available = live
        var resolved: [PaneID: [WindowID]] = [:]
        // Walked in flat leaf order, so which pane claims a window when two ask for
        // the same app is deterministic rather than dictionary order.
        let order = tree.leafIDs

        // Pass 1: exact identity matches, which keeps per-window placement
        // stable for apps the user has several windows of.
        for pane in order {
            for identity in persisted[pane] ?? [] {
                guard let index = available.firstIndex(where: {
                    $0.bundleID == identity.bundleID && $0.title == identity.titleHint
                }) else { continue }
                resolved[pane, default: []].append(available.remove(at: index).windowID)
            }
        }
        // Pass 2: same app, different title (renamed document, new project).
        for pane in order {
            for identity in persisted[pane] ?? [] {
                guard let index = available.firstIndex(where: { $0.bundleID == identity.bundleID }) else { continue }
                resolved[pane, default: []].append(available.remove(at: index).windowID)
            }
        }
        return ColumnStacks(tree: tree, panes: resolved)
    }

    /// The inverse: snapshot live membership into durable identities for saving.
    public static func identities(
        from stacks: ColumnStacks,
        snapshots: [WindowID: WindowSnapshot]
    ) -> [PaneID: [WindowIdentity]] {
        var result: [PaneID: [WindowIdentity]] = [:]
        for pane in stacks.paneIDs {
            result[pane] = stacks.windows(inPane: pane).compactMap { snapshots[$0]?.identity }
        }
        return result
    }
}
