import Foundation

/// What a multibuffer tab needs to come back after a relaunch: which lines of which files it
/// showed, with the marks on them, and which excerpts were folded. Not the text: the lines are
/// read from the files again, so the tab shows them as they are now. Unsaved edits are not kept
/// (they are written when the tab closes or the app quits).
///
/// Stored in `WorkbenchDocument.hostData`, as JSON.
struct IDEMultiBufferRecipe: Codable, Equatable {
    static let currentVersion = 1

    struct Mark: Codable, Equatable {
        var location: Int
        var length: Int
        var kind: Int
    }

    struct Excerpt: Codable, Equatable {
        /// Relative to the project when it lies inside it, else absolute.
        var path: String
        var isRelative: Bool
        /// 0-based first line and how many lines the excerpt covers in the file.
        var startLine: Int
        var lineCount: Int
        var isCollapsed: Bool
        var marks: [Mark]
        /// Hash of the text the marks are in: they come back only if the lines are still those.
        var marksFingerprint: UInt64?
    }

    var version = IDEMultiBufferRecipe.currentVersion
    var title: String
    var excerpts: [Excerpt]

    // MARK: - Writing

    /// The recipe for `excerpts`. A mark is kept only while its excerpt is unedited (an edited
    /// excerpt's marks no longer point at the right characters).
    static func make(
        title: String,
        excerpts: [IDEMultiBufferExcerpt],
        collapsed: Set<Int>,
        root: URL?
    ) -> IDEMultiBufferRecipe {
        let rootPath = root?.standardizedFileURL.path
        return IDEMultiBufferRecipe(title: title, excerpts: excerpts.map { excerpt in
            let path = excerpt.url.standardizedFileURL.path
            let isRelative = rootPath.map { path.hasPrefix($0 + "/") } ?? false
            let marks = excerpt.isDirty ? [] : excerpt.currentMarks
            return Excerpt(
                path: isRelative ? String(path.dropFirst(rootPath!.count + 1)) : path,
                isRelative: isRelative,
                startLine: excerpt.startLine,
                lineCount: max(1, excerpt.originalLineCount),
                isCollapsed: collapsed.contains(excerpt.id),
                marks: marks.map { Mark(location: $0.range.location, length: $0.range.length, kind: $0.kind.rawValue) },
                marksFingerprint: marks.isEmpty ? nil : Self.fingerprint(of: excerpt.originalText)
            )
        })
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    static func decode(_ data: Data) -> IDEMultiBufferRecipe? {
        guard let recipe = try? JSONDecoder().decode(IDEMultiBufferRecipe.self, from: data),
              recipe.version <= currentVersion else { return nil }
        return recipe
    }

    // MARK: - Reading

    /// The excerpts the recipe describes, read from `text` (a file's text now), with which of them
    /// were folded. An excerpt whose file cannot be read, or whose lines are gone, is left out.
    func excerpts(root: URL?, text: (URL) -> String?) -> (excerpts: [IDEMultiBufferExcerpt], collapsed: Set<Int>) {
        var result: [IDEMultiBufferExcerpt] = []
        var collapsed = Set<Int>()
        var cache: [URL: (units: [UInt16], lines: [NSRange])] = [:]
        for saved in excerpts {
            let url = (saved.isRelative ? root?.appendingPathComponent(saved.path) : URL(fileURLWithPath: saved.path))?
                .standardizedFileURL
            guard let url else { continue }
            if cache[url] == nil {
                guard let source = text(url) else { continue }
                let units = Array(source.utf16)
                cache[url] = (units, IDEMultiBufferLines.ranges(units))
            }
            guard let file = cache[url], saved.startLine >= 0, saved.startLine < file.lines.count else { continue }
            let last = min(file.lines.count - 1, saved.startLine + max(1, saved.lineCount) - 1)
            let from = file.lines[saved.startLine].location
            let to = NSMaxRange(file.lines[last])
            let body = IDEMultiBufferLines.string(file.units, NSRange(location: from, length: to - from))
            // A file that holds the header marker cannot be told apart from a header.
            guard !body.contains(IDEMultiBufferLayout.marker) else { continue }
            let keepsMarks = saved.marksFingerprint == Self.fingerprint(of: body)
            let length = (body as NSString).length
            let marks = keepsMarks
                ? saved.marks.compactMap { mark -> IDEMultiBufferMark? in
                    guard mark.location >= 0, mark.length > 0, mark.location + mark.length <= length,
                          let kind = IDEMultiBufferHit.Kind(rawValue: mark.kind) else { return nil }
                    return IDEMultiBufferMark(range: NSRange(location: mark.location, length: mark.length), kind: kind)
                }
                : []
            let id = result.count
            result.append(IDEMultiBufferExcerpt(
                id: id,
                url: url,
                startLine: saved.startLine,
                originalText: body,
                text: body,
                marks: marks,
                marksText: body
            ))
            if saved.isCollapsed { collapsed.insert(id) }
        }
        return (result, collapsed)
    }

    /// FNV-1a over the UTF-16 units: the same value on every launch (`Hasher` is seeded per run).
    static func fingerprint(of text: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for unit in text.utf16 {
            hash ^= UInt64(unit)
            hash &*= 1099511628211
        }
        return hash
    }
}
