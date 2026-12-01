import func EditorIntelligence.runDetached
import Foundation
import GitIntelligence
import Observation
import Penumbra

/// One block of lines that differs from `HEAD`: what the commit has there, what the buffer has, and the edit that puts
/// the commit's lines back.
struct IDEChangeHunk: Equatable {
    var kind: GutterChangeKind
    /// The lines `HEAD` has (empty for an added block).
    var oldText: String
    /// The lines the buffer has (empty for a deletion).
    var currentText: String
    var oldLineCount: Int
    var newLineCount: Int
    /// Replacing `rollbackRange` (UTF-16, in the buffer the hunk was computed from) with `rollbackText` undoes it.
    var rollbackRange: NSRange
    var rollbackText: String

    /// `oldText` cut to `maximumLines` lines for a popover, with a note on what was left out.
    func oldTextPreview(maximumLines: Int = 60) -> String {
        let lines = oldText.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.last == "" ? lines.dropLast() : lines[...]
        guard trimmed.count > maximumLines else { return trimmed.joined(separator: "\n") }
        return trimmed.prefix(maximumLines).joined(separator: "\n") + "\n… \(trimmed.count - maximumLines) more lines"
    }
}

/// Which lines of a buffer differ from `HEAD`, as gutter change marks.
///
/// Pure. A missing `HEAD` blob (a new file) is one added span. A NUL in the first 8 KB of either
/// side is treated as binary and draws nothing. The line diff is ``IDEDiffComputer/lineChunks``,
/// which skips Myers when the uncommon middle is longer than ``maximumMiddleLineCount``.
enum IDEChangeMarkerPresentation {
    static let maximumMiddleLineCount = 20_000
    private static let binaryPrefix = 8 * 1024

    static func changes(head: Data?, buffer: String, maximumMiddle: Int = maximumMiddleLineCount) -> [GutterChange] {
        if containsNUL(buffer.utf8.prefix(binaryPrefix)) { return [] }
        if let head, containsNUL(head.prefix(binaryPrefix)) { return [] }
        guard let head else {
            let count = IDEDiffText(buffer).lineCount
            return count > 0 ? [GutterChange(line: 1, lineCount: count, kind: .added)] : []
        }
        let chunks = IDEDiffComputer.lineChunks(
            left: IDEDiffText(String(decoding: head, as: UTF8.self)),
            right: IDEDiffText(buffer),
            maximumMiddle: maximumMiddle
        )
        return coalesce(chunks.map(change(from:)))
    }

    /// The edit that puts the change at `caretLine` (0-based) back to what `head` has there, with the
    /// text it replaces. Nil when the line is not in a change, the file is new (nothing to go back
    /// to) or binary.
    static func rollback(
        head: Data?, buffer: String, caretLine: Int, maximumMiddle: Int = maximumMiddleLineCount
    ) -> (range: NSRange, replacement: String, currentText: String)? {
        hunk(head: head, buffer: buffer, line: caretLine, maximumMiddle: maximumMiddle).map {
            ($0.rollbackRange, $0.rollbackText, $0.currentText)
        }
    }

    /// The block of lines at `line` (0-based; a deletion is on the boundary before its line) against `head`: what
    /// each side has there and the edit that rolls it back. Nil when the line is not in a change, the file is new
    /// (nothing to go back to) or binary.
    static func hunk(
        head: Data?, buffer: String, line: Int, maximumMiddle: Int = maximumMiddleLineCount
    ) -> IDEChangeHunk? {
        guard let head, !containsNUL(head.prefix(binaryPrefix)), !containsNUL(buffer.utf8.prefix(binaryPrefix)) else {
            return nil
        }
        let headText = IDEDiffText(String(decoding: head, as: UTF8.self))
        let bufferText = IDEDiffText(buffer)
        let chunks = IDEDiffComputer.lineChunks(left: headText, right: bufferText, maximumMiddle: maximumMiddle)
        guard let chunk = chunks.first(where: {
            $0.right.contains(line) || ($0.right.isEmpty && $0.right.lowerBound == line)
        }) else { return nil }
        let range = bufferText.range(ofLines: chunk.right)
        let oldText = (headText.string as NSString).substring(with: headText.range(ofLines: chunk.left))
        var replacement = oldText
        let endsWithBreak = buffer.utf16.last.map { $0 == 10 || $0 == 13 } ?? true
        // Lines going back after a last line that has no line break need one in front of them.
        if range.length == 0, range.location == (buffer as NSString).length, !endsWithBreak, !replacement.isEmpty {
            replacement = "\n" + replacement
        }
        let kind: GutterChangeKind
        switch chunk.kind {
        case .inserted: kind = .added
        case .deleted: kind = .deleted
        case .modified: kind = .modified
        }
        return IDEChangeHunk(
            kind: kind, oldText: oldText, currentText: (buffer as NSString).substring(with: range),
            oldLineCount: chunk.left.count, newLineCount: chunk.right.count, rollbackRange: range, rollbackText: replacement
        )
    }

    private static func change(from chunk: IDEDiffChunk) -> GutterChange {
        switch chunk.kind {
        case .inserted:
            return GutterChange(line: chunk.right.lowerBound + 1, lineCount: chunk.right.count, kind: .added)
        case .deleted:
            return GutterChange(line: chunk.right.lowerBound + 1, lineCount: 0, kind: .deleted, deletedLineCount: chunk.left.count)
        case .modified:
            return GutterChange(line: chunk.right.lowerBound + 1, lineCount: chunk.right.count, kind: .modified)
        }
    }

    private static func coalesce(_ changes: [GutterChange]) -> [GutterChange] {
        var result: [GutterChange] = []
        for change in changes {
            guard let last = result.last else {
                result.append(change)
                continue
            }
            if change.kind != .deleted, last.kind == change.kind, change.line == last.line + last.lineCount {
                result[result.count - 1] = GutterChange(line: last.line, lineCount: last.lineCount + change.lineCount, kind: last.kind)
            } else {
                result.append(change)
            }
        }
        return result
    }

    private static func containsNUL<S: Sequence>(_ bytes: S) -> Bool where S.Element == UInt8 {
        bytes.contains(0)
    }
}

/// The gutter stripe of lines that differ from `HEAD` (Git ▸ Highlight Changed Lines).
///
/// On by default inside a repository. One diff per editor runs after typing pauses, off the main
/// actor, against a cached `HEAD` blob. A result for a buffer the user has since changed is
/// dropped. Edits mark the touched lines in the stripe immediately; the diff replaces that guess.
@MainActor
@Observable
final class IDEChangeMarkerController {
    static let defaultsKey = "umbra.editor.highlightChangedLines"
    static let typingDelay: Duration = .milliseconds(400)

    private(set) var isEnabled: Bool
    /// A click on a mark of the stripe: the editor and the mark. The workspace opens its popover.
    @ObservationIgnored var onChangeClicked: ((TextView, GutterChangeClick) -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    @ObservationIgnored private var stamps: [ObjectIdentifier: Stamp] = [:]
    /// `HEAD` blobs by project-relative path, least-recently-used first in `headCacheRecency`.
    /// Unbounded this would pin one full file copy per file ever shown; browsing a large
    /// repository would grow it without limit, so stores go through `cacheHead(relativePath:data:)`.
    @ObservationIgnored private var headCache: [String: CachedHead] = [:]
    @ObservationIgnored private var headCacheRecency: [String] = []
    @ObservationIgnored private var headCacheBytes = 0
    /// Past this many files the least recently viewed file's blob is re-read from git.
    static let maxHeadCacheEntries = 128
    /// Past this many cached bytes the least recently viewed blobs go, even under the entry cap.
    static let maxHeadCacheBytes = 32 * 1024 * 1024

    private struct Stamp: Equatable {
        let path: String
        let generation: UInt64
    }

    private enum CachedHead {
        case missing
        case blob(Data)

        var byteCount: Int {
            switch self {
            case .missing: 0
            case .blob(let data): data.count
            }
        }
    }

    private struct HeadRead: Sendable {
        var data: Data?
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.defaultsKey) == nil {
            isEnabled = true
        } else {
            isEnabled = defaults.bool(forKey: Self.defaultsKey)
        }
    }

    func toggle() {
        isEnabled.toggle()
        defaults.set(isEnabled, forKey: Self.defaultsKey)
        stamps.removeAll()
    }

    /// `HEAD` moved (commit, checkout, pull): the cached blobs no longer match.
    func invalidateHeadCache() {
        headCache.removeAll()
        headCacheRecency.removeAll()
        headCacheBytes = 0
        stamps.removeAll()
    }

    func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        stamps.removeAll()
    }

    /// Hides the stripe and drops any diff still running for `textView`.
    func hide(on textView: TextView) {
        let key = ObjectIdentifier(textView)
        tasks[key]?.cancel()
        tasks[key] = nil
        stamps[key] = nil
        textView.showsGutterChangeStripe = false
        textView.gutterChangeClickHandler = nil
        textView.clearGutterChanges()
    }

    /// Fills the stripe of `textView` (showing `url`) when the feature is on and the file is in
    /// the repository. `force` skips the "nothing changed" check. `delay` waits before reading the
    /// buffer, so a burst of keystrokes starts one diff.
    func refresh(
        textView: TextView,
        url: URL?,
        git: IDEGitStatusModel,
        force: Bool = false,
        delay: Duration = typingDelay
    ) {
        let key = ObjectIdentifier(textView)
        guard isEnabled, let url, git.isRepository,
              let relative = git.repositoryRelativePath(for: url.path),
              git.status(for: url, isDirectory: false) != .ignored
        else {
            hide(on: textView)
            return
        }
        let generation = textView.contentGeneration
        if !force, stamps[key] == Stamp(path: relative, generation: generation), textView.showsGutterChangeStripe {
            return
        }
        tasks[key]?.cancel()
        textView.showsGutterChangeStripe = true
        textView.gutterChangeClickHandler = { [weak self, weak textView] click in
            guard let self, let textView else { return }
            self.onChangeClicked?(textView, click)
        }
        tasks[key] = Task { [weak self, weak textView] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let textView else { return }
            guard self.isEnabled, git.isRepository, git.repositoryRelativePath(for: url.path) == relative,
                  git.status(for: url, isDirectory: false) != .ignored
            else {
                self.hide(on: textView)
                return
            }
            let generation = textView.contentGeneration
            // Captured here, materialized off the main actor. Never `textView.text`.
            let export = textView.exportDocumentText()
            guard let head = await self.readHead(relativePath: relative, git: git) else { return }
            guard !Task.isCancelled, textView.contentGeneration == generation else { return }
            let blob = head.data
            let changes = await runDetached {
                IDEChangeMarkerPresentation.changes(head: blob, buffer: export.materializeUTF16Text())
            }
            guard !Task.isCancelled, textView.contentGeneration == generation, self.isEnabled else { return }
            textView.setGutterChanges(changes)
            self.stamps[key] = Stamp(path: relative, generation: generation)
            self.tasks[key] = nil
        }
    }

    private func readHead(relativePath: String, git: IDEGitStatusModel) async -> HeadRead? {
        if let cached = headCache[relativePath] {
            touchHead(relativePath)
            switch cached {
            case .missing: return HeadRead(data: nil)
            case .blob(let data): return HeadRead(data: data)
            }
        }
        let read = await git.headContents(relativePath: relativePath)
        guard read.found else { return nil }
        cacheHead(relativePath: relativePath, data: read.data)
        return HeadRead(data: read.data)
    }

    /// Stores a `HEAD` read, evicting least-recently-used entries past the bounds.
    func cacheHead(relativePath: String, data: Data?) {
        if let old = headCache[relativePath] {
            headCacheBytes -= old.byteCount
            headCacheRecency.removeAll { $0 == relativePath }
        }
        headCache[relativePath] = data.map { CachedHead.blob($0) } ?? .missing
        headCacheBytes += data?.count ?? 0
        headCacheRecency.append(relativePath)
        // The blob just stored is exempt: a single file larger than a cap stays cached
        // (re-reading it from git on every refresh would cost more) and only pushes out older entries.
        while headCache.count > Self.maxHeadCacheEntries || headCacheBytes > Self.maxHeadCacheBytes,
              headCacheRecency.count > 1 {
            guard let oldest = headCacheRecency.first else { break }
            headCacheRecency.removeFirst()
            if let removed = headCache.removeValue(forKey: oldest) {
                headCacheBytes -= removed.byteCount
            }
        }
    }

    /// Marks a cache hit as most recently used.
    private func touchHead(_ relativePath: String) {
        guard headCacheRecency.last != relativePath else { return }
        headCacheRecency.removeAll { $0 == relativePath }
        headCacheRecency.append(relativePath)
    }

    var headCacheEntryCount: Int { headCache.count }
    var headCacheByteCount: Int { headCacheBytes }
    func cachedHeadData(for relativePath: String) -> Data?? {
        guard let cached = headCache[relativePath] else { return nil }
        switch cached {
        case .missing: return .some(nil)
        case .blob(let data): return .some(data)
        }
    }
}
