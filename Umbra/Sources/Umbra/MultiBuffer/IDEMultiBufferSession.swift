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
    private(set) var excerpts: [IDEMultiBufferExcerpt] {
        didSet {
            cachedDraft = nil
            recoveryGeneration &+= 1
        }
    }

    /// A separate identity keeps recovery from replacing the restored, file-linked tab.
    private(set) var recoveryGeneration: UInt64 = 0

    private var cachedDraft: WorkbenchDocument?

    /// A detached draft can be reviewed even if the original files disappeared or changed.
    func recoveryDraft() -> WorkbenchDocument? {
        if let cachedDraft { return cachedDraft }
        let sections = excerpts.filter(\.isDirty).map { excerpt in
            "── \(excerpt.url.path):\(excerpt.startLine + 1) ──\n\(excerpt.text)"
        }
        guard !sections.isEmpty else { return nil }
        let draft = WorkbenchDocument(
            id: id, displayName: "Recovered excerpts — \(title)",
            text: sections.joined(separator: "\n\n"), isDirty: true
        )
        cachedDraft = draft
        return draft
    }
    private(set) var layout: IDEMultiBufferLayout
    /// Set by the viewer when the text changed and the excerpts have not read it back yet.
    var hasPendingText = false
    /// Open documents that own unsaved edits sent from this tab. Never resolve by path alone.
    var linkedSources: [UUID: URL] = [:]

    /// Changes only when live edits renumber the headers in the displayed document.
    private(set) var headerRevision: UInt64 = 0

    /// Only mirror whole, unchanged source spans. A displaced excerpt must go through the
    /// normal save planner, which can relocate it and report ambiguous matches.
    func mirrorEdits(to source: TextView, url: URL) -> Bool {
        guard source.isEditable, !source.isComposingText, !hasPendingText else { return false }
        let fileIndices = excerpts.indices.filter { excerpts[$0].url == url }
        let dirty = fileIndices.filter { excerpts[$0].isDirty }
        guard let first = dirty.first else { return false }
        // Validate in original coordinates. Even an unedited downstream excerpt must
        // still match before we move its anchor to a new source line.
        var shifts: [Int: Int] = [:]
        var delta = 0
        var edits: [(range: NSRange, text: String)] = []
        var previousEnd = 0
        for index in fileIndices where index >= first {
            let excerpt = excerpts[index]
            if delta != 0 { shifts[index] = delta }
            guard excerpt.isDirty || delta != 0 else { continue }
            let original = excerpt.originalText
            guard !original.isEmpty, !excerpt.text.isEmpty,
                  IDEMultiBufferLines.endsWithBreak(original) == IDEMultiBufferLines.endsWithBreak(excerpt.text),
                  let start = source.location(atLSP: TextLocation(lineNumber: excerpt.startLine, column: 0)),
                  start >= previousEnd else { return false }
            let range = NSRange(location: start, length: original.utf16.count)
            guard NSMaxRange(range) <= source.documentLength,
                  IDEMultiBufferLines.endsWithBreak(original) || NSMaxRange(range) == source.documentLength,
                  let live = source.text(in: range), live.utf16.elementsEqual(original.utf16) else { return false }
            previousEnd = NSMaxRange(range)
            guard excerpt.isDirty else { continue }
            delta += IDEMultiBufferSave.lineDelta(of: excerpt)
            // Leave unchanged context outside the replacement so source carets stay in place.
            let shared = zip(original, excerpt.text).prefix { $0.utf8.elementsEqual($1.utf8) }.count
            let prefix = original.prefix(shared)
            let old = original.dropFirst(prefix.count)
            let new = excerpt.text.dropFirst(prefix.count)
            let suffix = zip(old.reversed(), new.reversed()).prefix { $0.utf8.elementsEqual($1.utf8) }.count
            let replacement = String(new.dropLast(suffix))
            // TextView.replace normalizes inserted breaks. If that would change the
            // excerpt, leave this file staged so undo still has an exact baseline.
            let lineBreak = Character(source.lineEndings.symbol)
            guard !replacement.contains(where: {
                ($0 == "\r\n" || $0 == "\n" || $0 == "\r") && $0 != lineBreak
            }) else { return false }
            edits.append((NSRange(location: start + prefix.utf16.count, length: old.dropLast(suffix).utf16.count),
                          replacement))
        }
        guard TextEditApplicator.apply(replacements: edits, in: source, actionName: "Edit in Multibuffer") else {
            return false
        }
        for index in dirty { excerpts[index].originalText = excerpts[index].text }
        if !shifts.isEmpty {
            for (index, shift) in shifts { excerpts[index].startLine += shift }
            rebuildLayout()
            headerRevision &+= 1
        }
        return true
    }
    /// The excerpts the user folded, by id. The editor forgets its folds each time the text is laid
    /// out again, so the viewer asks for these ones to start collapsed (`IDEMultiBufferFoldingProvider`).
    private(set) var collapsedExcerptIDs: Set<Int> = []
    /// For a tab whose hits are a query that goes stale (the git changes): asks again. Reload uses
    /// it, for a tab without unsaved edits, to show what the query finds now.
    var removals: [IDEMultiBufferRemoval] = []
    var requery: (@MainActor () async -> [IDEMultiBufferHit])?
    /// What the user typed, by excerpt (`IDEMultiBufferUndoHistory`): the editor's own undo stack
    /// cannot outlive the text being laid out again, this one does.
    private(set) var undoHistory = IDEMultiBufferUndoHistory()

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
        // Growing an excerpt opens it, and so does the one it merged into.
        collapsedExcerptIDs.remove(excerpts[index].id)
        collapsedExcerptIDs.remove(result.excerpts[result.index].id)
        if result.excerpts.count == excerpts.count {
            // The same excerpt with lines around it: what was typed in it is still what was typed.
            let (prefix, suffix) = (result.prefix, result.suffix)
            undoHistory.remap(id: excerpts[index].id) { prefix + $0 + suffix }
        } else {
            // Two excerpts became one: steps in either would need the other's text too.
            let vanished = Set(excerpts.map(\.id)).subtracting(result.excerpts.map(\.id))
            undoHistory.forget(ids: vanished.union([excerpts[index].id, result.excerpts[result.index].id]))
        }
        excerpts = result.excerpts
        collapsedExcerptIDs.formIntersection(excerpts.map(\.id))
        rebuildLayout()
        return true
    }

    /// Restores which excerpts were folded, by excerpt id (a session rebuilt from a recipe).
    func restoreCollapsed(_ ids: Set<Int>) {
        collapsedExcerptIDs = ids.intersection(excerpts.map(\.id))
    }

    /// Whether the excerpt at `index` is folded.
    func isCollapsed(excerptAt index: Int) -> Bool {
        excerpts.indices.contains(index) && collapsedExcerptIDs.contains(excerpts[index].id)
    }

    /// For each excerpt in order: whether it starts folded.
    var collapsedFlags: [Bool] {
        excerpts.map { collapsedExcerptIDs.contains($0.id) }
    }

    /// Records what the editor shows: `states[i]` is the fold state of the excerpt at index `i`,
    /// nil for one the editor has no fold for (no body lines), which keeps what it had.
    func setCollapsed(_ states: [Bool?]) {
        for (index, state) in states.enumerated() where excerpts.indices.contains(index) {
            guard let state else { continue }
            if state {
                collapsedExcerptIDs.insert(excerpts[index].id)
            } else {
                collapsedExcerptIDs.remove(excerpts[index].id)
            }
        }
    }

    /// Opens the folded excerpts among `indices`. True when any was folded.
    @discardableResult
    func expandCollapsed(_ indices: some Sequence<Int>) -> Bool {
        var changed = false
        for index in indices where excerpts.indices.contains(index) {
            if collapsedExcerptIDs.remove(excerpts[index].id) != nil { changed = true }
        }
        return changed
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
        var before: [Int: String] = [:]
        var after: [Int: String] = [:]
        for index in excerpts.indices where excerpts[index].text != bodies[index] {
            before[excerpts[index].id] = excerpts[index].text
            after[excerpts[index].id] = bodies[index]
            excerpts[index].text = bodies[index]
        }
        undoHistory.record(before: before, after: after)
        return true
    }

    // MARK: - Undo

    /// Puts back the texts of the newest typing step. The excerpts it touched; nil when there is
    /// nothing to undo, or the excerpts no longer hold what the step left (the history is dropped).
    func undoEdit() -> [Int]? {
        guard let step = undoHistory.takeUndo(current: { text(ofExcerpt: $0) }) else { return nil }
        apply(step.before)
        return Array(step.before.keys)
    }

    /// Plays the step undone last again, on the same terms.
    func redoEdit() -> [Int]? {
        guard let step = undoHistory.takeRedo(current: { text(ofExcerpt: $0) }) else { return nil }
        apply(step.after)
        return Array(step.after.keys)
    }

    private func text(ofExcerpt id: Int) -> String? {
        excerpts.first { $0.id == id }?.text
    }

    private func apply(_ texts: [Int: String]) {
        for index in excerpts.indices {
            if let text = texts[excerpts[index].id] { excerpts[index].text = text }
        }
        rebuildLayout()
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

    /// Only a failed save offers review. Keep the source and draft snapshots local
    /// to the sheet so a later attempt always reads fresh text.
    var saveConflicts: [Conflict] = []
    var reviewingConflicts = false

    struct ConflictReview {
        let conflict: Conflict
        let excerpt: IDEMultiBufferExcerpt
        let source: String
        let current: String
    }

    enum Resolution { case keepStaged, useSource }

    func review(_ conflict: Conflict, source: String) -> ConflictReview? {
        guard !hasPendingText,
              let excerpt = excerpts.first(where: {
                  $0.url == conflict.url && $0.startLine + 1 == conflict.line && $0.isDirty
              }) else { return nil }
        let plan = planSave(of: conflict.url, source: source)
        guard plan.conflicts.contains(conflict) else { return nil }
        // Never propose replacing another excerpt's lines or a truncated range.
        let span = excerpt.startLine..<(excerpt.startLine + excerpt.originalLineCount)
        guard !span.isEmpty else { return nil }
        for other in excerpts where other.url == conflict.url && other.id != excerpt.id {
            let line = plan.placements[other.id] ?? other.startLine
            if span.overlaps(line..<(line + max(1, other.originalLineCount))) { return nil }
        }
        let units = Array(source.utf16)
        let lines = IDEMultiBufferLines.ranges(units)
        guard span.upperBound <= lines.count else { return nil }
        let start = lines[span.lowerBound].location
        let end = NSMaxRange(lines[span.upperBound - 1])
        let current = IDEMultiBufferLines.string(units, NSRange(location: start, length: end - start))
        guard !current.contains(IDEMultiBufferLayout.marker),
              IDEMultiBufferLines.endsWithBreak(current) == IDEMultiBufferLines.endsWithBreak(excerpt.originalText)
        else { return nil }
        return ConflictReview(conflict: conflict, excerpt: excerpt, source: source, current: current)
    }

    /// Resolving changes the baseline only. The usual save path still checks it before writing.
    func resolve(_ review: ConflictReview, as choice: Resolution, source: String) -> Bool {
        guard !hasPendingText, source.utf16.elementsEqual(review.source.utf16),
              let index = excerpts.firstIndex(where: { $0.id == review.excerpt.id }),
              excerpts[index] == review.excerpt,
              excerpts[index].text.utf16.elementsEqual(review.excerpt.text.utf16),
              self.review(review.conflict, source: source) != nil else { return false }
        let id = review.excerpt.id
        excerpts[index].originalText = review.current
        if choice == .useSource {
            undoHistory.record(before: [id: review.excerpt.text], after: [id: review.current])
            excerpts[index].text = review.current
        }
        saveConflicts.removeAll { $0 == review.conflict }
        rebuildLayout()
        return true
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
        /// What each saved excerpt said when the plan was made. The write is awaited, and typing
        /// can change the excerpt before it lands: only this text is on disk.
        let savedTexts: [Int: String]
        let conflicts: [Conflict]
    }

    /// The edits that write the dirty excerpts of `url` back, against `source` (the file as it
    /// is now: the open buffer, else the disk).
    func planSave(of url: URL, source: String) -> FilePlan {
        var edits: [EditorIntelligence.TextEdit] = []
        var placements: [Int: Int] = [:]
        var saved = Set<Int>()
        var savedTexts: [Int: String] = [:]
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
            savedTexts[excerpt.id] = excerpt.text
        }
        return FilePlan(url: url, source: source, edits: edits, placements: placements, saved: saved,
                        savedTexts: savedTexts, conflicts: conflicts)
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
                // The text that was written, not the text now: an edit typed while the save was
                // waiting stays an unsaved edit of the excerpt.
                let written = plan.savedTexts[excerpt.id] ?? excerpts[index].text
                shift += IDEMultiBufferLines.ranges(written).count - excerpts[index].originalLineCount
                excerpts[index].originalText = written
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
            // Its text is about to be what the file has: steps that start or end in the old text are moot.
            undoHistory.forget(ids: [excerpt.id])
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
    var mirrorsVisibleSources = ProcessInfo.processInfo.environment["UMBRA_LIVE_MULTIBUFFER"] == "1"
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
