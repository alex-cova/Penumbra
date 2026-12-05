import Foundation
import OSLog
import Penumbra

/// Bindings in `~/Library/Application Support/Umbra/keybindings.json`, applied after the chosen
/// preset. Each entry is `{ "key": "cmd+shift+k", "command": "toggleFindPanel" }`. A command of
/// `"-"` removes that key. A missing file leaves the preset unchanged.
enum IDEKeybindingFile {
    private struct Entry: Decodable {
        var key: String
        var command: String
    }

    static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Umbra/keybindings.json")
    }

    /// Problems found by the last `apply`, for a settings screen to show. Empty when the file is absent or clean.
    nonisolated(unsafe) private(set) static var lastIssues: [KeymapOverrideIssue] = []
    /// Set when the file exists but is not a JSON array of `{ "key", "command" }` entries.
    nonisolated(unsafe) private(set) static var lastFileProblem: String?

    private static let log = Logger(subsystem: "com.umbra.editor", category: "keybindings")

    static func apply(to map: inout Keymap) {
        lastIssues = []
        lastFileProblem = nil
        guard let url, let data = try? Data(contentsOf: url) else {
            return
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            lastFileProblem = "keybindings.json is not a JSON array of { \"key\", \"command\" } entries; it was ignored."
            log.warning("\(lastFileProblem ?? "", privacy: .public)")
            return
        }
        apply(entries.map { ($0.key, $0.command) }, to: &map)
    }

    /// What Settings shows: nothing wrong, or one line per problem.
    struct Report: Equatable {
        var fileExists: Bool
        var lines: [String]
        var isClean: Bool { lines.isEmpty }
    }

    /// Reads the file again against `preset` and reports what is wrong with it, without changing any live keymap.
    static func check(against preset: Keymap) -> Report {
        var scratch = preset
        apply(to: &scratch)
        let exists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        return report(fileExists: exists, fileProblem: lastFileProblem, issues: lastIssues)
    }

    static func report(fileExists: Bool, fileProblem: String?, issues: [KeymapOverrideIssue]) -> Report {
        Report(fileExists: fileExists, lines: [fileProblem].compactMap { $0 } + issues.map(\.message))
    }

    /// Creates `keybindings.json` with an empty list when there is none, and returns its location.
    static func createIfMissing() -> URL? {
        guard let url else { return nil }
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("[\n]\n".utf8).write(to: url)
        }
        return url
    }

    /// The same, for entries already read (tests, and a future settings editor).
    static func apply(_ entries: [(key: String, command: String)], to map: inout Keymap) {
        let issues = map.applyOverrides(entries)
        lastIssues = issues
        for issue in issues {
            log.warning("keybindings.json: \(issue.message, privacy: .public)")
        }
    }
}
