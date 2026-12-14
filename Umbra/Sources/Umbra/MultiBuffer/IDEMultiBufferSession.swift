import EditorIntelligence
import Foundation
import Penumbra

/// One multibuffer tab: the excerpts it shows and the text they are laid out as. Kept by
/// `IDEMultiBufferStore` under the tab's document id; the viewer draws it and reports edits back.
@MainActor
final class IDEMultiBufferSession {
    let id = UUID()
    /// What the tab is called ("Search: needle").
    let title: String
    /// The project the header paths are relative to.
    let projectRoot: URL?
    /// The language the viewer parses the whole text as: the excerpts' language when they share
    /// one, else the first excerpt language with a line comment (its comments hide the headers),
    /// each excerpt then injected in its own language (`injections`). Nil: plain text.
    let languageIdentifier: String?
    /// The excerpts are in more than one language.
    let isMixedLanguage: Bool
    let headerPrefix: String
    private(set) var excerpts: [IDEMultiBufferExcerpt]
    private(set) var layout: IDEMultiBufferLayout
    /// Set by the viewer when the text changed and the excerpts have not read it back yet.
    var hasPendingText = false

    init(title: String, projectRoot: URL?, excerpts: [IDEMultiBufferExcerpt]) {
        self.title = title
        self.projectRoot = projectRoot
        self.excerpts = excerpts
        let identifiers = excerpts.map { Self.languageIdentifier(of: $0.url) }
        // Highlighting needs a comment to hide the headers in; without one the text stays plain.
        let host = identifiers.first { IDEMultiBufferHeaderComment.prefix(forLanguageIdentifier: $0) != nil }
        let prefix = host.flatMap { IDEMultiBufferHeaderComment.prefix(forLanguageIdentifier: $0) }
        self.languageIdentifier = host
        self.isMixedLanguage = Set(identifiers).count > 1
        self.headerPrefix = prefix ?? ""
        self.layout = IDEMultiBufferLayout(
            excerpts: excerpts,
            titles: Self.titles(for: excerpts, root: projectRoot),
            headerPrefix: prefix ?? ""
        )
    }

    var isDirty: Bool { excerpts.contains(where: \.isDirty) }

    static func languageIdentifier(of url: URL) -> String {
        LanguageIdentifier.identifier(for: url) ?? "plain"
    }

    /// A file of the host language, for the grammar lookups that also look at the file name.
    var hostLanguageURL: URL? {
        guard let languageIdentifier else { return nil }
        return excerpts.first { Self.languageIdentifier(of: $0.url) == languageIdentifier }?.url
    }

    /// With excerpts in several languages: each excerpt's body and its language, for the viewer's
    /// language injections. An excerpt without a grammar is injected all the same (as "plain"),
    /// so the host language leaves it uncoloured instead of misreading it.
    var injections: [(range: NSRange, languageIdentifier: String)] {
        guard isMixedLanguage, languageIdentifier != nil else { return [] }
        var result: [(range: NSRange, languageIdentifier: String)] = []
        for (index, range) in layout.bodyRanges.enumerated() where range.length > 0 && excerpts.indices.contains(index) {
            result.append((range: range, languageIdentifier: Self.languageIdentifier(of: excerpts[index].url)))
        }
        return result
    }

    /// The row of the text that shows 1-based `line` of `url`, if an excerpt shows it.
    func row(showing url: URL, line: Int) -> Int? {
        let key = url.standardizedFileURL
        for (row, shown) in layout.sourceLines.enumerated() where shown == line {
            if excerpts[layout.rowExcerpts[row]].url.standardizedFileURL == key { return row }
        }
        return nil
    }

    /// The excerpt a row of the text belongs to.
    func excerptIndex(atRow row: Int) -> Int? {
        layout.rowExcerpts.indices.contains(row) ? layout.rowExcerpts[row] : excerpts.indices.last
    }

    /// Shows more lines around the excerpt at `index`, read from `source` (its file now). True
    /// when it grew or merged with a neighbour.
    @discardableResult
    func expand(excerptAt index: Int, up: Int, down: Int, source: String) -> Bool {
        guard let result = IDEMultiBufferExpansion.expand(excerpts, at: index, up: up, down: down, source: source) else {
            return false
        }
        excerpts = result.excerpts
        rebuildLayout()
        return true
    }

    /// The files the excerpts come from, each once, standardized.
    var sourceURLs: Set<URL> { Set(excerpts.map { $0.url.standardizedFileURL }) }
    var fileCount: Int { Set(excerpts.map(\.url)).count }

    /// The header text of each excerpt: its path in the project and the line it starts at.
    static func titles(for excerpts: [IDEMultiBufferExcerpt], root: URL?) -> [String] {
        excerpts.map { excerpt in
            "\(relativePath(of: excerpt.url, root: root)):\(excerpt.startLine + 1)"
        }
    }

    static func relativePath(of url: URL, root: URL?) -> String {
        let path = url.standardizedFileURL.path
        guard let root = root?.standardizedFileURL.path, path.hasPrefix(root + "/") else { return path }
        return String(path.dropFirst(root.count + 1))
    }

    /// Lays the excerpts out again (after a save or a refresh moved or changed them).
    func rebuildLayout() {
        layout = IDEMultiBufferLayout(
            excerpts: excerpts,
            titles: Self.titles(for: excerpts, root: projectRoot),
            headerPrefix: headerPrefix
        )
    }

    /// Reads the excerpts' texts back from the edited multibuffer text. False when the text no
    /// longer has one header per excerpt, which the edit guard should never let happen; the
    /// excerpts then keep what they had.
    @discardableResult
    func takeEdits(from text: String) -> Bool {
        hasPendingText = false
        guard let bodies = IDEMultiBufferLayout.bodies(
            in: text,
            headerPrefix: headerPrefix,
            originalTexts: excerpts.map(\.originalText)
        ) else { return false }
        for index in excerpts.indices where excerpts[index].text != bodies[index] {
            excerpts[index].text = bodies[index]
        }
        return true
    }

    /// The excerpt a row of the text belongs to, and the 1-based file line the row shows (the
    /// excerpt's first line on its header).
    func source(atRow row: Int) -> (url: URL, line: Int)? {
        guard layout.rowExcerpts.indices.contains(row) else {
            guard let last = excerpts.last else { return nil }
            return (last.url, last.startLine + max(1, last.originalLineCount))
        }
        let excerpt = excerpts[layout.rowExcerpts[row]]
        let line = layout.sourceLines[row] ?? (excerpt.startLine + 1)
        return (excerpt.url, line)
    }

    // MARK: - Saving

    /// One excerpt the save could not place: its lines changed in the file since they were read.
    struct Conflict: Equatable {
        let url: URL
        let line: Int
    }

    /// What `planSave` found for one file.
    struct FilePlan {
        let url: URL
        /// The source the plan was made against.
        let source: String
        let edits: [EditorIntelligence.TextEdit]
        /// For every excerpt of the file the save could place: where its lines start now.
        let placements: [Int: Int]
        let saved: Set<Int>
        let conflicts: [Conflict]
    }

    /// The edits that write the dirty excerpts of `url` back, against `source` (the file as it
    /// is now: the open buffer, else the disk).
    func planSave(of url: URL, source: String) -> FilePlan {
        var edits: [EditorIntelligence.TextEdit] = []
        var placements: [Int: Int] = [:]
        var saved = Set<Int>()
        var conflicts: [Conflict] = []
        var taken: [Range<Int>] = []
        for excerpt in excerpts where excerpt.url == url {
            guard let line = IDEMultiBufferSave.locate(excerpt.originalText, near: excerpt.startLine, in: source) else {
                if excerpt.isDirty { conflicts.append(Conflict(url: url, line: excerpt.startLine + 1)) }
                continue
            }
            let lines = line..<(line + max(1, excerpt.originalLineCount))
            // Two excerpts placed on the same lines (the file now repeats them): save neither.
            if taken.contains(where: { $0.overlaps(lines) }) {
                if excerpt.isDirty { conflicts.append(Conflict(url: url, line: excerpt.startLine + 1)) }
                continue
            }
            taken.append(lines)
            placements[excerpt.id] = line
            guard excerpt.isDirty, let edit = IDEMultiBufferSave.edit(for: excerpt, at: line, in: source) else { continue }
            edits.append(edit)
            saved.insert(excerpt.id)
        }
        return FilePlan(url: url, source: source, edits: edits, placements: placements, saved: saved, conflicts: conflicts)
    }

    /// The save of `plan` landed: the saved excerpts are clean again, and every placed excerpt of
    /// the file moves to where its lines are now.
    func didSave(_ plan: FilePlan) {
        let placed = excerpts.filter { $0.url == plan.url && plan.placements[$0.id] != nil }
            .sorted { plan.placements[$0.id]! < plan.placements[$1.id]! }
        var shift = 0
        for excerpt in placed {
            guard let index = excerpts.firstIndex(where: { $0.id == excerpt.id }),
                  let line = plan.placements[excerpt.id] else { continue }
            excerpts[index].startLine = line + shift
            if plan.saved.contains(excerpt.id) {
                shift += IDEMultiBufferSave.lineDelta(of: excerpts[index])
                excerpts[index].originalText = excerpts[index].text
            }
        }
    }

    // MARK: - Refreshing

    /// Brings the clean excerpts of `url` up to date with the file's `source`: an excerpt whose
    /// lines moved follows them, one whose lines changed shows what is there now. Excerpts with
    /// edits keep them. True when anything changed.
    @discardableResult
    func refresh(_ url: URL, source: String) -> Bool {
        let units = Array(source.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        var changed = false
        for index in excerpts.indices where excerpts[index].url == url && !excerpts[index].isDirty {
            let excerpt = excerpts[index]
            if let line = IDEMultiBufferSave.locate(excerpt.originalText, near: excerpt.startLine, in: source) {
                if line != excerpt.startLine {
                    excerpts[index].startLine = line
                    changed = true
                }
                continue
            }
            // The lines changed: show the same span of the file as it is now.
            guard !lines.isEmpty else { continue }
            let first = min(excerpt.startLine, lines.count - 1)
            let last = min(lines.count - 1, first + max(1, excerpt.originalLineCount) - 1)
            let from = lines[first].location
            let to = NSMaxRange(lines[last])
            let body = IDEMultiBufferLines.string(units, NSRange(location: from, length: to - from))
            guard !body.contains(IDEMultiBufferLayout.marker) else { continue }
            excerpts[index].startLine = first
            excerpts[index].originalText = body
            excerpts[index].text = body
            changed = true
        }
        return changed
    }
}

/// The multibuffer tabs' sessions, by document id.
@MainActor
final class IDEMultiBufferStore {
    private var sessions: [UUID: IDEMultiBufferSession] = [:]
    /// Files that changed since the shown multibuffers last caught up (live updates).
    var pendingSourceURLs: Set<URL> = []
    let liveRefresh = Debouncer()
    /// How long changes to the files have to pause before the multibuffers on screen follow.
    static let liveRefreshDelay: Duration = .milliseconds(300)

    var isEmpty: Bool { sessions.isEmpty }

    func register(_ session: IDEMultiBufferSession, for documentID: UUID) {
        sessions[documentID] = session
    }

    func session(for documentID: UUID) -> IDEMultiBufferSession? {
        sessions[documentID]
    }

    @discardableResult
    func removeSession(for documentID: UUID) -> IDEMultiBufferSession? {
        sessions.removeValue(forKey: documentID)
    }

    func documentID(of session: IDEMultiBufferSession) -> UUID? {
        sessions.first { $0.value === session }?.key
    }

    var all: [(documentID: UUID, session: IDEMultiBufferSession)] {
        sessions.map { ($0.key, $0.value) }
    }
}
