import AppKit
import Penumbra
import PenumbraLanguages

/// The files a user drops into Umbra's Application Support folder to change how code looks:
/// themes (`Themes/*.json`, the format of ``ThemePalette``) and highlight queries
/// (`Queries/<language>/highlights.scm`, read once per launch).
@MainActor
enum IDEUserFiles {
    static let themesDirectory = supportDirectory.appendingPathComponent("Themes", isDirectory: true)

    static let queriesDirectory = supportDirectory.appendingPathComponent("Queries", isDirectory: true)

    private static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.umbra.editor", isDirectory: true)
    }

    /// Problems found before a window existed to show them.
    private static var pendingProblems: [String] = []

    /// Replaces the user's themes with what the folder holds now.
    @discardableResult
    static func reloadThemes(from directory: URL = themesDirectory) -> [String] {
        ThemeCatalog.resetToBundled()
        return ThemeCatalog.load(contentsOf: directory).map(\.description)
    }

    /// Loads the user's themes at launch, before anything resolves a theme id.
    static func loadAtLaunch() {
        pendingProblems += reloadThemes()
        BundledLanguages.setQueryOverrides(directory: queriesDirectory) { problem in
            Task { @MainActor in queryProblem(problem) }
        }
    }

    /// A grammar is loaded when a file of its language first opens, so this can arrive at any time.
    private static func queryProblem(_ problem: String) {
        if let workspace = IDEWindowRegistry.shared.activeWorkspace {
            report([problem], to: workspace.notifications)
        } else {
            pendingProblems.append(problem)
        }
    }

    /// The problems found at launch, once: the first window to ask reports them.
    static func takeProblems() -> [String] {
        defer { pendingProblems = [] }
        return pendingProblems
    }

    static func report(_ problems: [String], to notifications: IDENotificationCenter) {
        guard !problems.isEmpty else { return }
        notifications.post(
            "Some customization files could not be loaded",
            detail: problems.joined(separator: "\n"),
            severity: .error
        )
    }

    /// Opens the folder in Finder, creating it first.
    static func reveal(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }
}
