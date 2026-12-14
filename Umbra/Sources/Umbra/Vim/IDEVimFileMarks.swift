import Foundation

/// Vim's file marks (`mA` to `mZ`): shared by every editor, so `'A` jumps back to a file from
/// anywhere. Each mark keeps its row and column, and follows edits made in the editor that set
/// it (two editors showing the same file both hear its edits, so only one of them moves it).
@MainActor
final class IDEVimFileMarks {
    struct Mark: Equatable {
        var path: String
        var row: Int
        var column: Int
        /// The engine whose edits move the mark.
        var owner: UUID
    }

    private(set) var marks: [Character: Mark] = [:]

    nonisolated static func isFileMark(_ name: Character) -> Bool {
        name.isASCII && name.isUppercase
    }

    func mark(_ name: Character) -> Mark? {
        marks[name]
    }

    func set(_ name: Character, _ mark: Mark) {
        marks[name] = mark
    }

    func remove(_ name: Character) {
        marks[name] = nil
    }

    /// Moves the marks `owner` set in `path` for one edit there.
    func follow(_ change: IDEVimTextChange, in path: String, owner: UUID) {
        for (name, mark) in marks where mark.owner == owner && mark.path == path {
            let moved = change.moved((mark.row, mark.column))
            marks[name] = Mark(path: path, row: moved.row, column: moved.column, owner: owner)
        }
    }
}
