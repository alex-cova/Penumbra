import AgentKit
import Foundation

/// One concrete line for what the run is doing while tools run: "Reading 3 files", "Editing Calc.java",
/// "Running ./gradlew test". Pure; the conversation computes it when a turn starts its tools, so the message box
/// never reads the transcript while it streams.
enum IDEAgentActivityText {
    struct Call: Equatable {
        var name: String
        var arguments: String
    }

    private static let readTools: Set<String> = [
        "read_file", "list_dir", "glob", "grep", "find_symbol", "explore_symbol", "go_to_definition", "find_usages",
        "hover", "git_status", "git_diff", "diagnostics", "show_file"
    ]
    private static let editTools: Set<String> = ["edit_file", "write_file", "apply_patch", "rename_symbol"]
    private static let maximumLength = 70

    /// The line for the calls now running, most consequential first (commands, then edits, then reading),
    /// at most two parts. Nil when there are no calls, so the caller keeps its own status.
    static func current(calls: [Call]) -> String? {
        guard !calls.isEmpty else {
            return nil
        }
        let commands = calls.filter { IDEAgentTranscriptRows.isCommandTool($0.name) }
        let edits = calls.filter { editTools.contains($0.name) }
        let reads = calls.filter { readTools.contains($0.name) }
        let others = calls.filter { call in
            !IDEAgentTranscriptRows.isCommandTool(call.name) && !editTools.contains(call.name) && !readTools.contains(call.name)
        }
        var parts: [String] = []
        if !commands.isEmpty { parts.append(commandText(commands)) }
        if !edits.isEmpty { parts.append(editText(edits)) }
        if !reads.isEmpty { parts.append(readText(reads)) }
        if parts.isEmpty, let first = others.first {
            parts.append(others.count == 1 ? "Running \(first.name)" : "Running \(others.count) tools")
        }
        return clip(parts.prefix(2).joined(separator: " · ") + "…")
    }

    private static func commandText(_ calls: [Call]) -> String {
        if calls.count > 1 {
            return "Running \(calls.count) commands"
        }
        let call = calls[0]
        guard let line = IDEAgentToolSummary.commandLine(name: call.name, arguments: call.arguments) else {
            return "Running a command"
        }
        return "Running \(line.split(whereSeparator: \.isNewline).first.map(String.init) ?? line)"
    }

    private static func editText(_ calls: [Call]) -> String {
        let files = Set(calls.compactMap { path(of: $0) })
        if files.count == 1, let file = files.first {
            return "Editing \(lastComponent(file))"
        }
        return files.count > 1 ? "Editing \(files.count) files" : "Editing"
    }

    private static func readText(_ calls: [Call]) -> String {
        let searches = calls.filter { ["glob", "grep", "find_symbol", "explore_symbol", "find_usages"].contains($0.name) }
        if searches.count == calls.count {
            return "Searching the project"
        }
        let files = Set(calls.compactMap { $0.name == "read_file" ? path(of: $0) : nil })
        if files.count == 1, calls.count == 1, let file = files.first {
            return "Reading \(lastComponent(file))"
        }
        if !files.isEmpty {
            return "Reading \(files.count) \(files.count == 1 ? "file" : "files")"
        }
        return "Looking through the project"
    }

    private static func path(of call: Call) -> String? {
        (try? JSONValue(parsing: call.arguments))?.objectValue?["path"]?.stringValue
    }

    private static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    private static func clip(_ text: String) -> String {
        text.count <= maximumLength ? text : String(text.prefix(maximumLength - 1)) + "…"
    }
}
