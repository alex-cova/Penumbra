import EditorIntelligence
import Foundation

extension IDEWorkspace {
    /// Opens a `path:line:column` a console printed. The caret goes to the position, not a selected line; a file that
    /// is not there (build output of an older checkout, another machine) is said so instead of doing nothing.
    func openConsoleLocation(path: String, line: Int, column: Int?) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            reportRunProblem("\(url.lastPathComponent) is not at \(url.deletingLastPathComponent().path) any more.")
            return
        }
        let text = openBufferText(for: url) ?? (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let position = TextPosition(line: max(0, line - 1), column: max(0, (column ?? 1) - 1), utf16Offset: 0)
        let nsRange = ProblemLocator.nsRange(for: EditorIntelligence.TextRange(start: position, end: position), in: text)
        let document = workbench.allDocuments().first { $0.url?.standardizedFileURL == url }
        let resolved = TextPosition(line: position.line, column: position.column, utf16Offset: nsRange.location)
        _ = openNavigationLocation(Location(
            documentID: document?.documentID ?? DocumentID(),
            url: url,
            range: EditorIntelligence.TextRange(start: resolved, end: resolved),
            displayName: url.lastPathComponent
        ))
    }
}
