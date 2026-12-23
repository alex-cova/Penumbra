import Foundation
import Observation
import Penumbra

/// The window's editor hosts, one per pane: the bounded cache that creates them on first use, which
/// panes have one, and the layout epoch the root view watches to rebuild its pane tree.
///
/// What a host is wired to (the window's delegate callbacks, the intelligence controller) is the
/// window's business, so it hands the registry a `makeHost` closure. Reading a host is a dictionary
/// lookup; nothing here is on a per-keystroke path beyond that.
@MainActor
@Observable
final class IDEEditorHostRegistry {
    /// Bumped when the pane tree is rebuilt, so the root view re-reads it. The layout is a tree of
    /// classes edited in place, so a change in it is otherwise invisible to observation.
    private(set) var layoutEpoch: UInt64 = 0
    @ObservationIgnored let cache = EditorHostCache<UUID, IDEEditorPaneHost>(maxEntries: 16)
    /// Panes that have asked for a host (the cache may have evicted some).
    @ObservationIgnored private(set) var hostedPaneIDs: Set<UUID> = []
    @ObservationIgnored var makeHost: ((UUID) -> IDEEditorPaneHost)?

    /// The pane's host, created on first use.
    func host(for paneID: UUID) -> IDEEditorPaneHost {
        hostedPaneIDs.insert(paneID)
        return cache.host(for: paneID) {
            guard let makeHost else { preconditionFailure("IDEEditorHostRegistry.makeHost was never set") }
            return makeHost(paneID)
        }
    }

    /// The pane's host if it exists; never creates one.
    func peek(_ paneID: UUID) -> IDEEditorPaneHost? {
        cache.peek(paneID)
    }

    /// Every host that exists now; creates none.
    var existing: [IDEEditorPaneHost] { hostedPaneIDs.compactMap(cache.peek) }

    /// Drops one pane's host (the pane closed).
    func discard(_ paneID: UUID) {
        cache.remove(paneID)
        hostedPaneIDs.remove(paneID)
    }

    /// Keeps the hosts of `live` panes and drops the rest.
    func prune(keeping live: Set<UUID>) {
        for id in hostedPaneIDs.subtracting(live) {
            cache.remove(id)
        }
        hostedPaneIDs = live
    }

    func bumpLayoutEpoch() {
        layoutEpoch += 1
    }
}
