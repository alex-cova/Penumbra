import func EditorIntelligence.runDetached
import AppKit
import Foundation
import GitIntelligence
import Observation

enum IDEDiffLayout: String, Sendable {
    case sideBySide
    case unified
}

/// The diff viewer's options, shared by every diff tab and kept across launches.
struct IDEDiffSettings: Equatable {
    var layout: IDEDiffLayout = .sideBySide
    var whitespace: IDEDiffWhitespacePolicy = .none
    var highlight: IDEDiffHighlightMode = .words
    var collapsesUnchanged = false
    var synchronizesScrolling = true

    /// The keys of the diff tabs. History and the Changes preview keep their own
    /// (`embeddedPrefix`, `changesPrefix`) so a layout pick in one does not move the others.
    static let tabPrefix = "umbra.diff."
    static let embeddedPrefix = "umbra.diff.history."
    static let changesPrefix = "umbra.diff.changes."

    /// `defaultLayout` applies until the user picked one under `prefix`.
    static func load(
        from defaults: UserDefaults = .standard,
        prefix: String = tabPrefix,
        defaultLayout: IDEDiffLayout = .sideBySide
    ) -> IDEDiffSettings {
        var settings = IDEDiffSettings()
        settings.layout = defaultLayout
        if let raw = defaults.string(forKey: prefix + "layout"), let value = IDEDiffLayout(rawValue: raw) { settings.layout = value }
        if let raw = defaults.string(forKey: prefix + "whitespace"), let value = IDEDiffWhitespacePolicy(rawValue: raw) { settings.whitespace = value }
        if let raw = defaults.string(forKey: prefix + "highlight"), let value = IDEDiffHighlightMode(rawValue: raw) { settings.highlight = value }
        if defaults.object(forKey: prefix + "collapse") != nil { settings.collapsesUnchanged = defaults.bool(forKey: prefix + "collapse") }
        if defaults.object(forKey: prefix + "syncScroll") != nil { settings.synchronizesScrolling = defaults.bool(forKey: prefix + "syncScroll") }
        return settings
    }

    func save(to defaults: UserDefaults = .standard, prefix: String = tabPrefix) {
        defaults.set(layout.rawValue, forKey: prefix + "layout")
        defaults.set(whitespace.rawValue, forKey: prefix + "whitespace")
        defaults.set(highlight.rawValue, forKey: prefix + "highlight")
        defaults.set(collapsesUnchanged, forKey: prefix + "collapse")
        defaults.set(synchronizesScrolling, forKey: prefix + "syncScroll")
    }
}

/// One side as loaded.
enum IDEDiffContent: Sendable, Equatable {
    case text(String)
    /// Text that was not valid UTF-8, decoded with replacement characters. Fine to show, never
    /// to write back: saving it would rewrite the file's bytes.
    case lossyText(String)
    /// Not text (a NUL in its first bytes): there is nothing to compare line by line.
    case binary
    case failed(String)
}

/// What one diff tab shows: the request, both texts and the chunks between them. The texts are
/// loaded and the chunks computed off the main actor; a newer load or edit drops older results.
@MainActor
@Observable
final class IDEDiffSession {
    enum State: Equatable {
        case loading
        case ready
        case binary
        case failed(String)
    }

    private(set) var request: IDEDiffRequest
    /// The files Previous/Next File step through (the Changes list or a commit's files).
    private(set) var siblings: [IDEDiffRequest]
    /// Where `settings` persist: the tabs share one set, the History pane's viewer has its own.
    let settingsPrefix: String
    var settings: IDEDiffSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(prefix: settingsPrefix)
            if settings.whitespace != oldValue.whitespace || settings.highlight != oldValue.highlight {
                recompute()
            } else {
                onPresentationChanged?()
            }
        }
    }
    private(set) var state: State = .loading
    private(set) var left = IDEDiffText("")
    private(set) var right = IDEDiffText("")
    private(set) var chunks: [IDEDiffChunk] = []
    /// The chunk the caret is in or was last moved to, for the "2 of 5" counter.
    var currentChunkIndex: Int?
    /// Set when the right side is the working tree but cannot be edited here (its editor tab
    /// holds unsaved changes).
    private(set) var readOnlyReason: String?
    /// The right side has edits not yet written to disk.
    private(set) var isRightDirty = false
    /// The right text changed and the chunks have not caught up yet: hunk buttons wait.
    private(set) var isStale = false
    private(set) var isBusy = false
    /// A git or save failure to show above the texts.
    private(set) var message: String?

    var isRightEditable: Bool {
        request.isRightEditable && readOnlyReason == nil && state == .ready
    }

    var siblingIndex: Int? {
        siblings.firstIndex { $0.id == request.id }
    }

    // MARK: Host hooks

    /// Reads one side. Supplied by the workspace (git, disk, open editors).
    @ObservationIgnored var loadContent: (@MainActor (IDEDiffSource) async -> IDEDiffContent)?
    /// Why the working tree cannot be edited right now, or nil.
    @ObservationIgnored var readOnlyReasonProvider: (@MainActor (String) -> String?)?
    /// Applies a hunk to git's index; the closure reports the failure message, or nil.
    @ObservationIgnored var applyIndexPatch: (@MainActor (GitHunkApply) async -> String?)?
    /// The index blob id of a relative path, read when the diff loads so a later apply can refuse a stale hunk.
    @ObservationIgnored var indexBlobID: (@MainActor (String) async -> String?)?
    /// `:path` as of the load that produced `chunks`. Nil when the index has no blob for the file.
    @ObservationIgnored private(set) var hunkBaseBlobID: String?
    /// The line of the right side (0-based) the viewer should open on, when the tab was opened from a change in the
    /// editor's gutter. Used once: the first reveal takes it.
    @ObservationIgnored var revealRightLine: Int?
    /// Called after the right side was written to disk.
    @ObservationIgnored var onSaved: (@MainActor (String) -> Void)?
    /// Asked before a save writes over a file that changed on disk since it was loaded here; true
    /// overwrites. Without a handler the save goes ahead.
    @ObservationIgnored var confirmOverwrite: (@MainActor (String) -> Bool)?
    /// The working tree's text as this session last read or wrote it, to tell whether someone else
    /// changed the file before a save.
    @ObservationIgnored private var loadedWorkingTreeText: String?
    /// Called when Previous/Next File swapped the request, so the tab can retitle.
    @ObservationIgnored var onRequestChanged: (@MainActor () -> Void)?
    /// The viewer's hooks: new texts to show, new chunks to paint, options to apply.
    @ObservationIgnored var onTextsLoaded: (() -> Void)?
    @ObservationIgnored var onChunksChanged: (() -> Void)?
    @ObservationIgnored var onPresentationChanged: (() -> Void)?
    /// The viewer's current right text, read when the session needs it (save, stage).
    @ObservationIgnored var currentRightText: (() -> String)?

    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var computeGeneration = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var computeTask: Task<Void, Never>?
    @ObservationIgnored private let edit = Debouncer()

    init(
        request: IDEDiffRequest,
        siblings: [IDEDiffRequest],
        settings: IDEDiffSettings = .load(),
        settingsPrefix: String = IDEDiffSettings.tabPrefix
    ) {
        self.request = request
        self.siblings = siblings.isEmpty ? [request] : siblings
        self.settings = settings
        self.settingsPrefix = settingsPrefix
    }

    func cancel() {
        loadTask?.cancel()
        computeTask?.cancel()
        edit.cancel()
    }

    // MARK: Loading

    func reload() {
        loadTask?.cancel()
        edit.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        let request = request
        if chunks.isEmpty { state = .loading }
        loadTask = Task { [weak self] in
            guard let self, let loadContent = self.loadContent else { return }
            // The index blob id is read before the texts: if the index moves while they load, the id
            // is the older one, so a hunk built from the newer text is refused instead of applied.
            var baseBlobID: String?
            if let path = request.repositoryRelativePath, request.indexAction != nil {
                baseBlobID = await self.indexBlobID?(path)
            }
            async let leftContent = loadContent(request.left.source)
            async let rightContent = loadContent(request.right.source)
            let (leftLoaded, rightLoaded) = await (leftContent, rightContent)
            guard !Task.isCancelled, generation == self.loadGeneration else { return }
            switch (leftLoaded, rightLoaded) {
            case (.failed(let message), _), (_, .failed(let message)):
                self.state = .failed(message)
                self.chunks = []
                self.onTextsLoaded?()
            case (.binary, _), (_, .binary):
                self.state = .binary
                self.chunks = []
                self.onTextsLoaded?()
            case (.text(let leftText), .text(let rightText)), (.lossyText(let leftText), .text(let rightText)),
                 (.text(let leftText), .lossyText(let rightText)), (.lossyText(let leftText), .lossyText(let rightText)):
                if request.workingTreePath != nil { self.loadedWorkingTreeText = rightText }
                var readOnlyReason = request.workingTreePath.flatMap { self.readOnlyReasonProvider?($0) }
                if readOnlyReason == nil, request.workingTreePath != nil, case .lossyText = rightLoaded {
                    readOnlyReason = Self.notUTF8Reason
                }
                if self.state == .ready, leftText == self.left.string, rightText == self.right.string {
                    // Nothing moved (a refresh after an unrelated change): keep the views as they are.
                    if readOnlyReason != self.readOnlyReason {
                        self.readOnlyReason = readOnlyReason
                        self.onPresentationChanged?()
                    }
                    return
                }
                self.hunkBaseBlobID = baseBlobID
                self.left = IDEDiffText(leftText)
                self.right = IDEDiffText(rightText)
                self.isRightDirty = false
                self.readOnlyReason = readOnlyReason
                self.state = .ready
                self.onTextsLoaded?()
                self.recompute()
            }
        }
    }

    /// The right text view changed. The chunks follow after a short pause, so typing never waits
    /// for a diff.
    func rightTextDidChange() {
        isRightDirty = true
        isStale = true
        edit.schedule(after: .milliseconds(200)) { [weak self] in
            guard let self, let text = self.currentRightText?() else { return }
            self.right = IDEDiffText(text)
            self.recompute()
        }
    }

    private func recompute() {
        guard state == .ready else { return }
        computeTask?.cancel()
        computeGeneration += 1
        let generation = computeGeneration
        let left = left
        let right = right
        let whitespace = settings.whitespace
        let highlight = settings.highlight
        computeTask = Task { [weak self] in
            let chunks = await runDetached(priority: .userInitiated) {
                IDEDiffComputer.chunks(left: left, right: right, whitespace: whitespace, highlight: highlight)
            }
            guard let self, !Task.isCancelled, generation == self.computeGeneration else { return }
            self.chunks = chunks
            self.isStale = false
            if let current = self.currentChunkIndex, current >= chunks.count {
                self.currentChunkIndex = chunks.isEmpty ? nil : chunks.count - 1
            }
            self.onChunksChanged?()
        }
    }

    // MARK: Files

    func canMoveToFile(by step: Int) -> Bool {
        guard let index = siblingIndex else { return false }
        return siblings.indices.contains(index + step)
    }

    /// Previous/Next File: shows the neighbouring request in this tab. Unsaved edits are saved
    /// first, as IntelliJ does.
    func moveToFile(by step: Int) {
        guard let index = siblingIndex, siblings.indices.contains(index + step) else { return }
        show(request: siblings[index + step])
    }

    /// Shows another comparison in this session (Previous/Next File, or the History pane picking a
    /// file). Unsaved edits are saved first; the new texts load and the viewer reveals the first
    /// change when they arrive.
    /// `siblings` replaces the files Previous/Next File walk (another commit's, say).
    func show(request newRequest: IDEDiffRequest, siblings newSiblings: [IDEDiffRequest]? = nil) {
        if let newSiblings { siblings = newSiblings.isEmpty ? [newRequest] : newSiblings }
        guard newRequest.id != request.id else { return }
        save()
        request = newRequest
        state = .loading
        currentChunkIndex = nil
        chunks = []
        message = nil
        onRequestChanged?()
        reload()
    }

    /// A `\r` that is not the first half of `\r\n`.
    private static let bareCarriageReturn = /\r(?!\n)/

    static let notUTF8Reason = "This file is not UTF-8; edit it in the editor tab"

    // MARK: Hunks

    /// Why this comparison cannot be staged from the texts on screen, or nil.
    private func indexRefusal() -> String? {
        if isRightDirty || request.workingTreePath.flatMap({ readOnlyReasonProvider?($0) }) != nil {
            return "Save the file before staging hunks. Unsaved editor text is not written to the index."
        }
        if request.comparesDistinctPaths {
            return "This change renames or copies the file. Stage or unstage the whole file."
        }
        if readOnlyReason == Self.notUTF8Reason {
            return "This file is not UTF-8. Stage the whole file instead."
        }
        // Umbra ends a line at a bare CR; git does not, so the hunk's line numbers would not be git's.
        if left.string.contains(Self.bareCarriageReturn) || right.string.contains(Self.bareCarriageReturn) {
            return "This file contains a lone carriage return, which git does not count as a line break. Stage the whole file instead."
        }
        return nil
    }

    /// Stages (or, for HEAD ↔ index, unstages) one chunk: git swaps those lines in the index blob the diff was read from.
    func applyToIndex(chunkAt index: Int) {
        guard let action = request.indexAction, chunks.indices.contains(index),
              let path = request.repositoryRelativePath, let applyIndexPatch else { return }
        if let refusal = indexRefusal() {
            message = refusal
            return
        }
        guard let patch = IDEDiffPatchBuilder.patch(for: chunks[index], left: left, right: right, path: path) else {
            message = "Only a final line break changed here; stage the whole file instead."
            return
        }
        let request = GitHunkApply(
            relativePath: path, baseBlobID: hunkBaseBlobID, patch: patch, reverse: action == .unstage
        )
        run(request, with: applyIndexPatch)
    }

    /// The chunks that hold any of the selected lines (0-based lines of the left and right text).
    func chunkIndexes(touchingLeft selectedLeft: Set<Int>, right selectedRight: Set<Int>) -> [Int] {
        chunks.indices.filter { index in
            chunks[index].left.contains { selectedLeft.contains($0) } || chunks[index].right.contains { selectedRight.contains($0) }
        }
    }

    /// Stages (or unstages) only the selected lines. The selection must lie in one change: a second
    /// change would need the index as the first left it, which the blob guard refuses to assume.
    func applySelectedLines(left selectedLeft: Set<Int>, right selectedRight: Set<Int>) {
        guard let action = request.indexAction, let path = request.repositoryRelativePath, let applyIndexPatch else { return }
        if let refusal = indexRefusal() {
            message = refusal
            return
        }
        let touched = chunkIndexes(touchingLeft: selectedLeft, right: selectedRight)
        guard let chunk = touched.first else {
            message = "Select lines inside a change first."
            return
        }
        guard touched.count == 1 else {
            message = "The selection spans \(touched.count) changes. Select lines inside one change, or stage the hunks."
            return
        }
        do {
            let patch = try IDEDiffPatchBuilder.selectedLinesPatch(
                for: chunks[chunk], left: left, right: right, path: path,
                direction: action == .stage ? .stage : .unstage, selectedLeft: selectedLeft, selectedRight: selectedRight
            )
            run(GitHunkApply(relativePath: path, baseBlobID: hunkBaseBlobID, patch: patch, reverse: false), with: applyIndexPatch)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    private func run(_ request: GitHunkApply, with apply: @escaping @MainActor (GitHunkApply) async -> String?) {
        isBusy = true
        Task { [weak self] in
            let failure = await apply(request)
            guard let self else { return }
            self.isBusy = false
            self.message = failure
            if failure == nil { self.reload() }
        }
    }

    /// Writes the right side to disk when it was edited here.
    func save() {
        guard isRightDirty, let path = request.workingTreePath, let text = currentRightText?() else { return }
        let url = URL(fileURLWithPath: path)
        if let data = try? Data(contentsOf: url) {
            // Writing UTF-8 over bytes that are not would change every character outside ASCII.
            guard let disk = String(data: data, encoding: .utf8) else {
                message = "Not saved: \((path as NSString).lastPathComponent) is not UTF-8. Edit it in the editor tab."
                return
            }
            if let loaded = loadedWorkingTreeText, disk != loaded, !(confirmOverwrite?(path) ?? true) {
                message = "Not saved: \((path as NSString).lastPathComponent) changed on disk."
                return
            }
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            loadedWorkingTreeText = text
            isRightDirty = false
            message = nil
            onSaved?(path)
        } catch {
            message = "Could not save \((path as NSString).lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: Navigation

    /// The chunk ``revealRightLine`` asks for (the one covering it, else the next one), and forgets the request.
    func takeRevealChunk() -> Int? {
        defer { revealRightLine = nil }
        guard let line = revealRightLine else { return nil }
        return chunkIndex(containing: line, onRight: true) ?? chunks.firstIndex { $0.right.lowerBound >= line }
    }

    /// The chunk to go to from `line` (0-based, on `rightSide` or the left), or nil past the end.
    func chunkIndex(after line: Int, onRight rightSide: Bool) -> Int? {
        chunks.firstIndex { (rightSide ? $0.right.lowerBound : $0.left.lowerBound) > line }
    }

    func chunkIndex(before line: Int, onRight rightSide: Bool) -> Int? {
        chunks.lastIndex { (rightSide ? $0.right.lowerBound : $0.left.lowerBound) < line }
    }

    /// The chunk covering `line`, or nil.
    func chunkIndex(containing line: Int, onRight rightSide: Bool) -> Int? {
        chunks.firstIndex { chunk in
            let range = rightSide ? chunk.right : chunk.left
            return range.isEmpty ? range.lowerBound == line : range.contains(line)
        }
    }

    /// Maps a line on one side to the other: unchanged lines one to one, a line inside a change
    /// proportionally into the other side's lines. Used for synchronized scrolling and F4.
    func mapLine(_ line: Double, fromRight: Bool) -> Double {
        var delta = 0.0
        for chunk in chunks {
            let from = fromRight ? chunk.right : chunk.left
            let to = fromRight ? chunk.left : chunk.right
            if line < Double(from.lowerBound) {
                return line + delta
            }
            if line < Double(from.upperBound) {
                let fraction = (line - Double(from.lowerBound)) / Double(max(from.count, 1))
                return Double(to.lowerBound) + fraction * Double(to.count)
            }
            delta = Double(to.upperBound) - Double(from.upperBound)
        }
        return line + delta
    }

    func clearMessage() {
        message = nil
    }
}
