import EditorIntelligence
import Foundation
import Observation

/// One refactoring as it was applied, with what it takes to undo and redo it as a whole.
///
/// The editor's undo stack cannot do this: it belongs to a pane (a tab switch clears it), it does not reach files that
/// are closed, and it does not move or restore files. So the window keeps its own record: for every file the text it
/// had before and after, where it was and where it went, and which files the refactoring created or deleted. Undoing
/// replays the record backwards through the same applier, so an open file changes in its buffer (one undo step there)
/// and a closed one is rewritten on disk. Pure value type: the inverse edit and the conflict check take their input as
/// arguments, so they are tested without a window.
struct IDERefactoringTransaction: Identifiable, Sendable {
    enum Kind: Sendable { case edited, created, deleted }

    /// What happened to one file.
    struct Change: Sendable {
        /// Where the file was before the refactoring (and where a created or deleted file is).
        let original: URL
        /// Where it is after (differs from `original` when the file was renamed or moved).
        let current: URL
        /// The text before and after; nil where no text was recorded (a file that was only renamed, or one that did not exist).
        let before: String?
        let after: String?
        let kind: Kind
    }

    enum Direction: Sendable { case undo, redo }

    /// What a file is like right now, for the conflict check.
    struct FileState: Sendable, Equatable {
        var exists: Bool
        var text: String?
    }

    let id = UUID()
    /// The refactoring's name ("Rename", "Change Method Signature"). It is also the name of the undo group the edit
    /// made in each open buffer, which is how ⌘Z recognises it.
    let name: String
    let changes: [Change]

    /// Every path the refactoring touched, standardized.
    var touchedPaths: Set<String> {
        Set(changes.flatMap { [$0.original.standardizedFileURL.path, $0.current.standardizedFileURL.path] })
    }

    func touches(_ url: URL) -> Bool { touchedPaths.contains(url.standardizedFileURL.path) }

    /// Number of UTF-16 units held, for the size cap.
    var storedSize: Int {
        changes.reduce(0) { $0 + ($1.before?.utf16.count ?? 0) + ($1.after?.utf16.count ?? 0) }
    }

    // MARK: - Conflicts

    /// Indices of the changes whose files are no longer as this direction expects: edited since the refactoring, in the
    /// way, or gone. A file that is already gone where it should be deleted is not a conflict (nothing to do).
    func conflicts(_ direction: Direction, state: (URL) -> FileState) -> [Int] {
        var result: [Int] = []
        for (index, change) in changes.enumerated() {
            switch (change.kind, direction) {
            case (.created, .undo):
                let found = state(change.current)
                if found.exists, found.text != change.after { result.append(index) }
            case (.created, .redo):
                if state(change.current).exists { result.append(index) }
            case (.deleted, .undo):
                if state(change.original).exists { result.append(index) }
            case (.deleted, .redo):
                let found = state(change.original)
                if found.exists, found.text != change.before { result.append(index) }
            case (.edited, _):
                let source = direction == .undo ? change.current : change.original
                let destination = direction == .undo ? change.original : change.current
                let expected = direction == .undo ? change.after : change.before
                let found = state(source)
                if !found.exists || (expected != nil && found.text != expected) {
                    result.append(index)
                } else if source != destination, state(destination).exists {
                    result.append(index)
                }
            }
        }
        return result
    }

    // MARK: - The inverse

    /// The edit that takes the files from where this direction finds them to where it leaves them, leaving out the
    /// changes at `skipping` (conflicts the user chose to leave alone). Created files are created first, text is
    /// rewritten at each file's current place, renames follow, and files to delete go last: the applier's own order.
    func edit(_ direction: Direction, skipping: Set<Int> = []) -> WorkspaceEdit {
        var edit = WorkspaceEdit(title: direction == .undo ? "Undo \(name)" : "Redo \(name)")
        for (index, change) in changes.enumerated() where !skipping.contains(index) {
            switch (change.kind, direction) {
            case (.created, .undo), (.deleted, .redo):
                edit.fileDeletions.append(change.kind == .created ? change.current : change.original)
            case (.created, .redo):
                edit.fileCreations.append((change.current, change.after ?? ""))
            case (.deleted, .undo):
                edit.fileCreations.append((change.original, change.before ?? ""))
            case (.edited, _):
                let source = direction == .undo ? change.current : change.original
                let destination = direction == .undo ? change.original : change.current
                let from = direction == .undo ? change.after : change.before
                let to = direction == .undo ? change.before : change.after
                if let from, let to, let textEdit = Self.replacement(from: from, to: to) {
                    edit.changes[source, default: []].append(textEdit)
                }
                if source != destination { edit.fileRenames.append((source, destination)) }
            }
        }
        return edit
    }

    /// One edit that turns `old` into `new`: the span between their common prefix and suffix, in UTF-16 units.
    /// Nil when they are equal.
    static func replacement(from old: String, to new: String) -> TextEdit? {
        guard old != new else { return nil }
        let a = Array(old.utf16)
        let b = Array(new.utf16)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        // Never cut inside a surrogate pair: two different emoji can share their first unit, and a lone half would
        // not survive being turned back into a string.
        if prefix > 0, (0xD800...0xDBFF).contains(a[prefix - 1]) { prefix -= 1 }
        if suffix > 0, (0xDC00...0xDFFF).contains(a[a.count - suffix]) { suffix -= 1 }
        func position(_ offset: Int) -> TextPosition {
            var line = 0
            var lineStart = 0
            for index in 0..<offset where a[index] == 0x0A {
                line += 1
                lineStart = index + 1
            }
            return TextPosition(line: line, column: offset - lineStart, utf16Offset: offset)
        }
        let replacement = String(decoding: b[prefix..<(b.count - suffix)], as: UTF16.self)
        return TextEdit(
            range: EditorIntelligence.TextRange(start: position(prefix), end: position(a.count - suffix)), replacement: replacement)
    }
}

/// What the user chose when files have changed since the refactoring.
enum IDERefactoringConflictChoice: Sendable {
    /// Take the refactoring back everywhere else and leave those files as they are.
    case skipThose
    case cancel
}

/// The window's refactorings, newest last, with the ones that were undone ready to redo. Capped, and cleared of its redo
/// stack whenever a new refactoring is applied (as any undo stack is).
@MainActor
@Observable
final class IDERefactoringHistory {
    static let capacity = 20
    /// More text than this (UTF-16 units, before plus after, all files) is not kept: undoing it would hold too much.
    static let sizeLimit = 64_000_000

    private(set) var undoStack: [IDERefactoringTransaction] = []
    private(set) var redoStack: [IDERefactoringTransaction] = []
    /// Set while an undo or redo runs, so a second one does not start on top of it.
    @ObservationIgnored var isRunning = false
    /// Asked when files changed since the refactoring. Tests replace it; the default shows an alert.
    @ObservationIgnored var conflictResolver: @MainActor (_ name: String, _ files: [String]) -> IDERefactoringConflictChoice = IDERefactoringHistory.askAboutConflicts

    var undoTitle: String? { undoStack.last.map { "Undo \($0.name)" } }
    var redoTitle: String? { redoStack.last.map { "Redo \($0.name)" } }

    func record(_ transaction: IDERefactoringTransaction) {
        undoStack.append(transaction)
        if undoStack.count > Self.capacity { undoStack.removeFirst(undoStack.count - Self.capacity) }
        redoStack.removeAll()
    }

    func finish(_ direction: IDERefactoringTransaction.Direction) {
        switch direction {
        case .undo: if let top = undoStack.popLast() { redoStack.append(top) }
        case .redo: if let top = redoStack.popLast() { undoStack.append(top) }
        }
    }

    func clear() {
        undoStack.removeAll()
        redoStack.removeAll()
    }

    private static func askAboutConflicts(_ name: String, _ files: [String]) -> IDERefactoringConflictChoice {
        let shown = files.prefix(8).joined(separator: "\n")
        let more = files.count > 8 ? "\n…and \(files.count - 8) more" : ""
        var alert = IDEAlert.choice(
            "Some files changed since \(name)",
            detail: "These files are not as the refactoring left them, so they would be overwritten:\n\n\(shown)\(more)",
            buttons: [.init(title: "Undo the Rest"), .init(title: "Cancel")])
        return alert.runModal() == 0 ? .skipThose : .cancel
    }
}
