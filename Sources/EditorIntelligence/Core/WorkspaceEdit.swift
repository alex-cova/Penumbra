import Foundation

/// A set of text edits across several files, plus file renames, produced by a refactoring
/// (rename, move, organize imports project-wide). Editor-agnostic: the host decides how each file
/// is edited (a live text view, or the file on disk).
///
/// Edits inside one file address the *original* text of that file and must not overlap; hosts
/// apply them from the end of the file to the start (see ``orderedEdits(for:)``).
public struct WorkspaceEdit: Sendable {
    /// Text a file must still hold for its edits to be right: what the plan replaced, where it was.
    public struct Precondition: Hashable, Sendable {
        public let range: TextRange
        public let expected: String
        /// The whole line the range starts on, when the plan knows it. The replaced text alone can't tell
        /// `id` from the start of `identifier`.
        public let line: String?

        public init(range: TextRange, expected: String, line: String? = nil) {
            self.range = range
            self.expected = expected
            self.line = line
        }
    }

    public var changes: [URL: [TextEdit]]
    /// Checked by the host before anything changes, keyed like `changes`. A file that no longer matches means
    /// the edit was planned from other text.
    public var preconditions: [URL: [Precondition]]
    /// File renames to perform after the text edits, in order. Edits address the old URLs.
    public var fileRenames: [(from: URL, to: URL)]
    /// Files to create before anything else, with their contents. A host refuses one that exists.
    public var fileCreations: [(url: URL, contents: String)]
    /// Files to delete after text edits and renames (e.g. safe delete of a top-level class).
    public var fileDeletions: [URL]
    /// Non-fatal notes for the user (name conflicts, skipped read-only files).
    public var warnings: [String]
    /// What the edit is called when a host records it (the refactoring's title); nil for an anonymous edit.
    public var title: String?

    public init(
        changes: [URL: [TextEdit]] = [:],
        fileRenames: [(from: URL, to: URL)] = [],
        fileDeletions: [URL] = [],
        warnings: [String] = [],
        fileCreations: [(url: URL, contents: String)] = [],
        title: String? = nil,
        preconditions: [URL: [Precondition]] = [:]
    ) {
        self.preconditions = preconditions
        self.changes = changes
        self.fileRenames = fileRenames
        self.fileDeletions = fileDeletions
        self.fileCreations = fileCreations
        self.warnings = warnings
        self.title = title
    }

    public var isEmpty: Bool {
        fileRenames.isEmpty && fileDeletions.isEmpty && fileCreations.isEmpty && changes.values.allSatisfy(\.isEmpty)
    }

    public var editCount: Int {
        changes.values.reduce(0) { $0 + $1.count }
    }

    /// Files with at least one edit, sorted by path.
    public var affectedURLs: [URL] {
        changes.filter { !$0.value.isEmpty }.keys.sorted { $0.path < $1.path }
    }

    /// The edits for `url` sorted from the end of the file to the start, the order in which they
    /// can be applied one by one without shifting the ones still to come. Edits at the same start
    /// keep their reverse relative order.
    public func orderedEdits(for url: URL) -> [TextEdit] {
        let indexed = (changes[url] ?? []).enumerated()
        return indexed.sorted { lhs, rhs in
            let l = Self.sortKey(lhs.element.range.start)
            let r = Self.sortKey(rhs.element.range.start)
            if l != r { return l.lexicographicallyPrecedes(r) == false }
            return lhs.offset > rhs.offset
        }.map(\.element)
    }

    /// A problem that makes a workspace edit unsafe to apply.
    public enum Issue: Equatable, Sendable {
        case overlappingEdits(url: URL, first: TextRange, second: TextRange)
        case invalidRange(url: URL, range: TextRange)
        case duplicateFileRenameSource(URL)
        case duplicateFileRenameTarget(URL)
        case duplicateFileDeletion(URL)
        case duplicateFileCreation(URL)
    }

    /// Checks that no two edits in a file overlap, no range is inverted, and file renames don't
    /// collide. An empty result means the edit is safe to apply.
    public func validate() -> [Issue] {
        var issues: [Issue] = []
        for url in affectedURLs {
            let edits = (changes[url] ?? []).sorted {
                Self.sortKey($0.range.start).lexicographicallyPrecedes(Self.sortKey($1.range.start))
            }
            var previous: TextEdit?
            for edit in edits {
                if Self.sortKey(edit.range.end).lexicographicallyPrecedes(Self.sortKey(edit.range.start)) {
                    issues.append(.invalidRange(url: url, range: edit.range))
                    continue
                }
                if let previous,
                   Self.sortKey(edit.range.start).lexicographicallyPrecedes(Self.sortKey(previous.range.end)) {
                    issues.append(.overlappingEdits(url: url, first: previous.range, second: edit.range))
                }
                previous = edit
            }
        }
        var sources = Set<URL>()
        var targets = Set<URL>()
        for rename in fileRenames {
            if !sources.insert(rename.from.standardizedFileURL).inserted {
                issues.append(.duplicateFileRenameSource(rename.from))
            }
            if !targets.insert(rename.to.standardizedFileURL).inserted {
                issues.append(.duplicateFileRenameTarget(rename.to))
            }
        }
        var creations = Set<URL>()
        for creation in fileCreations where !creations.insert(creation.url.standardizedFileURL).inserted {
            issues.append(.duplicateFileCreation(creation.url))
        }
        var deletions = Set<URL>()
        for url in fileDeletions {
            if !deletions.insert(url.standardizedFileURL).inserted {
                issues.append(.duplicateFileDeletion(url))
            }
        }
        return issues
    }

    private static func sortKey(_ position: TextPosition) -> [Int] {
        [position.line, position.column]
    }

    // MARK: - Applying to a string

    public enum ApplyError: Error, Equatable, LocalizedError, Sendable {
        case rangeOutOfBounds
        case overlappingEdits

        public var errorDescription: String? {
            switch self {
            case .rangeOutOfBounds: return "An edit points outside the file; it changed since the rename was planned."
            case .overlappingEdits: return "Two edits overlap."
            }
        }
    }

    /// Applies `edits` (addressing `text` by line and column, UTF-16 columns) and returns the new
    /// text. For hosts that edit a file that isn't open in an editor.
    public static func apply(_ edits: [TextEdit], to text: String) throws -> String {
        let ns = text as NSString
        let lineStarts = lineStartOffsets(in: ns)
        var resolved: [(range: NSRange, replacement: String, index: Int)] = []
        for (index, edit) in edits.enumerated() {
            let range = try nsRange(edit.range, lineStarts: lineStarts, length: ns.length)
            resolved.append((range, edit.replacement, index))
        }
        resolved.sort {
            $0.range.location != $1.range.location ? $0.range.location < $1.range.location : $0.index < $1.index
        }
        for pair in zip(resolved, resolved.dropFirst()) where pair.1.range.location < NSMaxRange(pair.0.range) {
            throw ApplyError.overlappingEdits
        }
        let result = NSMutableString(string: text)
        for edit in resolved.reversed() {
            result.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return result as String
    }

    /// The first precondition `text` no longer meets, or nil when the file is as the plan expected.
    public static func unmetPrecondition(_ preconditions: [Precondition], in text: String) -> Precondition? {
        let ns = text as NSString
        let lineStarts = lineStartOffsets(in: ns)
        return preconditions.first { precondition in
            guard let range = try? nsRange(precondition.range, lineStarts: lineStarts, length: ns.length) else {
                return true
            }
            if let line = precondition.line, !isLine(line, at: precondition.range.start.line, of: ns, lineStarts: lineStarts) {
                return true
            }
            return ns.substring(with: range) != precondition.expected
        }
    }

    private static func isLine(_ line: String, at number: Int, of text: NSString, lineStarts: [Int]) -> Bool {
        let start = lineStarts[number]
        var end = number + 1 < lineStarts.count ? lineStarts[number + 1] : text.length
        while end > start, text.character(at: end - 1) == 0x0A || text.character(at: end - 1) == 0x0D {
            end -= 1
        }
        return text.substring(with: NSRange(location: start, length: end - start)) == line
    }

    private static func nsRange(_ range: TextRange, lineStarts: [Int], length: Int) throws -> NSRange {
        func offset(_ position: TextPosition) throws -> Int {
            guard position.line >= 0, position.line < lineStarts.count, position.column >= 0 else {
                throw ApplyError.rangeOutOfBounds
            }
            let lineEnd = position.line + 1 < lineStarts.count ? lineStarts[position.line + 1] : length
            let value = lineStarts[position.line] + position.column
            guard value <= lineEnd else {
                throw ApplyError.rangeOutOfBounds
            }
            return value
        }
        let start = try offset(range.start)
        let end = try offset(range.end)
        guard end >= start else {
            throw ApplyError.rangeOutOfBounds
        }
        return NSRange(location: start, length: end - start)
    }

    /// UTF-16 offset of the start of every line (`\n`, `\r\n` and lone `\r` end a line).
    static func lineStartOffsets(in text: NSString) -> [Int] {
        var starts = [0]
        var index = 0
        let length = text.length
        while index < length {
            let unit = text.character(at: index)
            if unit == 0x0A {
                starts.append(index + 1)
            } else if unit == 0x0D {
                if index + 1 < length, text.character(at: index + 1) == 0x0A { index += 1 }
                starts.append(index + 1)
            }
            index += 1
        }
        return starts
    }
}

/// What a host reports after applying a ``WorkspaceEdit``.
public struct WorkspaceEditApplyResult: Sendable {
    public var appliedFiles: [URL]
    public var renamedFiles: [(from: URL, to: URL)]
    public var deletedFiles: [URL]
    public var createdFiles: [URL]
    public var failures: [URL: String]

    public init(
        appliedFiles: [URL] = [],
        renamedFiles: [(from: URL, to: URL)] = [],
        deletedFiles: [URL] = [],
        failures: [URL: String] = [:],
        createdFiles: [URL] = []
    ) {
        self.appliedFiles = appliedFiles
        self.renamedFiles = renamedFiles
        self.deletedFiles = deletedFiles
        self.createdFiles = createdFiles
        self.failures = failures
    }

    public var isSuccess: Bool { failures.isEmpty }
}
