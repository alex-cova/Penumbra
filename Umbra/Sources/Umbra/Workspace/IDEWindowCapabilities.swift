import AppKit
import EditorIntelligence
import Foundation
import Penumbra

/// An editor a feature paints on or reads from: its text view and the file it shows.
struct IDEEditorHandle {
    let textView: TextView
    let url: URL?
}

// The window operations the feature controllers keep asking for. Each host protocol
// (`IDEDebuggerHost`, `IDEProfilerHost`, `IDEJavaRunHost`, …) composes the few it needs and adds only
// what is its own; `IDEWorkspace` conforms to all of them below, and the tests' `FakeEditorWindow`
// stands in for them. A new controller should reuse these before declaring another member.

/// The folder the window has open.
@MainActor
protocol IDEProjectRoot: AnyObject {
    var projectRootURL: URL? { get }
}

/// The window and its alerts, for sheets and prompts.
@MainActor
protocol IDEWindowAccess: AnyObject {
    var window: NSWindow? { get }
    var alertPresenter: any IDEAlertPresenting { get }
}

/// Tells the user why something did not start (a line in the build console, which is shown).
@MainActor
protocol IDEProblemReporting: AnyObject {
    func reportRunProblem(_ message: String)
}

/// Reading the editors: buffers, the active editor and every pane's editor.
@MainActor
protocol IDEEditorAccess: AnyObject {
    /// The text of `url` if it is open, unsaved edits included.
    func openBufferText(for url: URL) -> String?
    /// The active pane's editor: caret, selection and where a popup anchors.
    var activeEditor: IDEEditorHandle? { get }
    /// Every pane's live editor.
    var visibleEditors: [IDEEditorHandle] { get }
}

/// Opening files from a feature.
@MainActor
protocol IDEEditorNavigation: AnyObject {
    /// Opens `file` at `line`, selecting the line or leaving the caret at its start.
    func revealSource(file: URL, line: Int, selectsLine: Bool)
    func openSource(file: URL) async
}

extension IDEEditorNavigation {
    /// Opens `file` at `line` with the line selected.
    func revealSource(file: URL, line: Int) {
        revealSource(file: file, line: line, selectsLine: true)
    }
}

extension IDEWorkspace: IDEProjectRoot, IDEWindowAccess, IDEProblemReporting, IDEEditorAccess, IDEEditorNavigation {

    var activeEditor: IDEEditorHandle? {
        IDEEditorHandle(
            textView: host(for: workbench.activePaneID).textView,
            url: workbench.activePane.selectedDocument?.url
        )
    }

    var visibleEditors: [IDEEditorHandle] {
        workbench.panes.compactMap { pane in
            guard let textView = editorHosts.peek(pane.id)?.textView else { return nil }
            return IDEEditorHandle(textView: textView, url: pane.selectedDocument?.url)
        }
    }

    func openSource(file: URL) async {
        await openDocument(from: file)
    }

    // MARK: - Navigation

    /// Opens `file` at `line` and selects the line (a program that stopped there, a test, a frame). The
    /// execution point passes `selectsLine: false`: it puts the caret at the line's start and leaves the line to
    /// the background band of `refreshExecutionLineBackgrounds`.
    func revealSource(file: URL, line: Int, selectsLine: Bool) {
        let text = openBufferText(for: file) ?? (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let start = TextPosition(line: max(0, line - 1), column: 0, utf16Offset: 0)
        let end = TextPosition(line: max(0, line - 1), column: Int.max / 2, utf16Offset: 0)
        let nsRange = ProblemLocator.nsRange(for: EditorIntelligence.TextRange(start: start, end: end), in: text)
        let stopped = Self.canonicalFilePath(file.path)
        let document = workbench.allDocuments().first { document in
            guard let path = document.url?.path else { return false }
            return Self.canonicalFilePath(path) == stopped
        }
        let url = document?.url ?? file
        _ = openNavigationLocation(Location(
            documentID: document?.documentID ?? DocumentID(),
            url: url,
            range: EditorIntelligence.TextRange(
                start: TextPosition(line: start.line, column: 0, utf16Offset: nsRange.location),
                end: selectsLine
                    ? TextPosition(line: start.line, column: nsRange.length, utf16Offset: nsRange.location + nsRange.length)
                    : TextPosition(line: start.line, column: 0, utf16Offset: nsRange.location)
            ),
            displayName: file.lastPathComponent
        ))
    }

    /// `realpath`. Foundation leaves `/var` unresolved, so a document and a compiler path for the
    /// same file would not compare equal.
    private static func canonicalFilePath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else { return path }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
