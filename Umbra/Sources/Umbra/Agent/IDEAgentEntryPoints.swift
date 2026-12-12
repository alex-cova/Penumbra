import AgentKit
import AppKit
import EditorIntelligence
import Foundation
import Penumbra

/// The messages the editor's "Ask Agent" and "Fix with Agent" entry points compose.
enum IDEAgentPrompts {
    /// Longer selections are cut; the agent can read the rest of the file itself.
    static let selectionLimit = 8_000

    static func aboutSelection(path: String, startLine: Int, endLine: Int, text: String) -> String {
        var code = text
        var note = ""
        if code.count > selectionLimit {
            code = String(code.prefix(selectionLimit))
            note = "\n(The selection was cut here; read the file for the rest.)"
        }
        // A fence the code can't close early.
        var fence = "```"
        while code.contains(fence) { fence += "`" }
        let range = startLine == endLine ? "line \(startLine)" : "lines \(startLine)–\(endLine)"
        let language = URL(fileURLWithPath: path).pathExtension.lowercased()
        let body = code.hasSuffix("\n") ? String(code.dropLast()) : code
        return "About `\(path)`, \(range):\n\n\(fence)\(language)\n\(body)\n\(fence)\(note)\n\n"
    }

    /// What "Run with Agent" sends for a Markdown file: the selection if there is one, else the whole
    /// text, without leading YAML frontmatter. `nil` when nothing is left to send. `@refs` stay as
    /// written; the chat attaches them when the message is sent.
    static func markdownRun(text: String, selection: String?) -> String? {
        let source: String
        if let selection, !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            source = selection
        } else {
            source = MarkdownFrontmatter.parse(text).body
        }
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func fixProblem(path: String, line: Int, column: Int, severity: String, source: String, message: String) -> String {
        let reporter = source.isEmpty ? "" : " (reported by \(source))"
        return """
        Fix this \(severity.lowercased()) in `\(path)` at line \(line), column \(column)\(reporter):

        \(message)

        Read the code around it, fix the cause rather than hiding the message, and check diagnostics for the file when you are done.
        """
    }
}

extension IDEAgentController {
    /// Puts `text` in the composer and shows the panel, or sends it at once when `send` is set and
    /// a message can be sent now. A draft the user was typing is kept either way: it is restored
    /// after a send and extended otherwise.
    func compose(_ text: String, send shouldSend: Bool) {
        showPanel()
        if shouldSend, !isRunning, settings.hasAcceptedDisclosure {
            let previous = draft
            draft = text
            send()
            // `send()` refuses without an open project; keep the text rather than lose it.
            if draft.isEmpty { draft = previous }
            return
        }
        draft = draft.isEmpty ? text : draft + "\n\n" + text
    }
}
