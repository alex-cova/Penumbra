import Foundation

/// What the Git workspace remembers per repository: pane sizes and visibility, the last destination and
/// the selected commit. Pure and `Codable`; `IDEGitWorkspaceController` loads it when a repository
/// opens and saves it when it changes, in `UserDefaults` on this Mac (it is not part of the session).
struct IDEGitWorkspaceLayoutState: Codable, Equatable, Sendable {
    static let defaultSidebarWidth = 248.0
    static let defaultInspectorWidth = 400.0
    static let sidebarRange = 180.0...420.0
    static let inspectorRange = 300.0...720.0

    var destination: IDEGitWorkspaceDestination = .history
    var sidebarWidth = defaultSidebarWidth
    var inspectorWidth = defaultInspectorWidth
    var showsSidebar = true
    var showsInspector = true
    var selectedCommit: String?
    var branchFilter: String?
    var authorFilter: String?

    /// Widths a hand-edited or older file could not make nonsensical.
    func clamped() -> IDEGitWorkspaceLayoutState {
        var copy = self
        copy.sidebarWidth = min(max(sidebarWidth, Self.sidebarRange.lowerBound), Self.sidebarRange.upperBound)
        copy.inspectorWidth = min(max(inspectorWidth, Self.inspectorRange.lowerBound), Self.inspectorRange.upperBound)
        return copy
    }

    static func defaultsKey(repositoryKey: String) -> String { "umbra.git.workspace.\(repositoryKey)" }

    static func load(repositoryKey: String, defaults: UserDefaults = .standard) -> IDEGitWorkspaceLayoutState {
        guard let data = defaults.data(forKey: defaultsKey(repositoryKey: repositoryKey)),
              let state = try? JSONDecoder().decode(IDEGitWorkspaceLayoutState.self, from: data)
        else { return IDEGitWorkspaceLayoutState() }
        return state.clamped()
    }

    func save(repositoryKey: String, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey(repositoryKey: repositoryKey))
    }
}

/// The places the sidebar lists. Branches live in the sidebar's ref tree, not a destination of their own.
enum IDEGitWorkspaceDestination: String, Codable, CaseIterable, Identifiable, Sendable {
    case history
    case changes
    case stashes
    case worktrees
    case undoHistory
    case submodules

    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: "History"
        case .changes: "Changes"
        case .stashes: "Stashes"
        case .worktrees: "Worktrees"
        case .undoHistory: "Undo History"
        case .submodules: "Submodules"
        }
    }

    var symbolName: String {
        switch self {
        case .history: "circle.hexagongrid"
        case .changes: "plusminus"
        case .stashes: "tray.full"
        case .worktrees: "square.stack.3d.up"
        case .undoHistory: "arrow.uturn.backward.circle"
        case .submodules: "shippingbox"
        }
    }
}
