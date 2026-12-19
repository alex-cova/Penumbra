import Foundation

/// A drag of changed files between the Staged and Unstaged sections of the Changes list. The rows
/// are dragged as file URLs (so a drop on the editor opens them); what they stood for, a whole
/// selection and the section they came from, is kept here while the drag lasts.
@MainActor
final class IDEGitChangeDrag {
    static let shared = IDEGitChangeDrag()

    private(set) var source: IDEGitChangeSection?
    private(set) var paths: [String] = []

    func begin(from section: IDEGitChangeSection, paths: [String]) {
        source = section
        self.paths = paths
    }

    func end() {
        source = nil
        paths = []
    }

    /// The paths a drop of `dropped` onto `destination` acts on, or none: a drop back onto the
    /// section it came from does nothing (staging a half-staged file again would stage the rest of
    /// it), and conflicts are resolved, not moved.
    func targets(dropped: [String], onto destination: IDEGitChangeSection, changes: [IDEGitChange]) -> [String] {
        guard let source, source != destination, destination != .conflict, source != .conflict else { return [] }
        let wanted = Set(paths.isEmpty ? dropped : (dropped.contains { paths.contains($0) } ? paths : dropped))
        return changes.compactMap { change in
            guard wanted.contains(change.path) else { return nil }
            switch destination {
            case .staged: return change.unstaged != nil && change.unstaged != .conflicted ? change.path : nil
            case .unstaged: return change.staged != nil && change.staged != .conflicted ? change.path : nil
            case .conflict: return nil
            }
        }
    }
}
