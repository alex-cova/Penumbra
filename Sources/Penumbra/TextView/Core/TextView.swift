import Foundation
import os
// swiftlint:disable file_length type_body_length
@preconcurrency import AppKit
import CoreText
import EditorIntelligence
import simd

/// A single, non-blocking snapshot of Metal renderer counters.
public struct MetalPerformanceStats: Sendable {
    public let fragmentCount: Int
    public let glyphInstanceCount: Int
    public let solidInstanceCount: Int
    public let coverageAtlasBytes: Int
    public let colorAtlasBytes: Int
    public let drawNanosP95: Double
    public let rasterCapSkipCount: Int
    public let instanceRebuildNanos: Int
    public let decorationBuildCount: Int
    public let glyphBufferRebuildCount: Int
    public let solidBufferRebuildCount: Int
    /// Dirty-page glyph rebuilds (incremental), as opposed to `glyphBufferRebuildCount` (full).
    public let dirtyGlyphRebuildCount: Int
    /// Fragments whose glyphs were extracted from their `CTLine` (not reused or translated).
    public let glyphExtractCount: Int
}

/// Sendable document export for background tokenization without exposing piece-tree internals.
public struct DocumentTextExport: Sendable {
    private let snapshot: PieceTreeContentSnapshot?
    private let fallback: String

    init(snapshot: PieceTreeContentSnapshot?, fallback: String) {
        self.snapshot = snapshot
        self.fallback = fallback
    }

    /// How many times a document has been turned into a string through an export since the process
    /// started (`@_spi(Benchmarks) import Penumbra`). The copy runs wherever the caller runs it,
    /// usually off the main actor, so it never shows in a main-thread count; a host that exports
    /// on every caret move shows here.
    @_spi(Benchmarks)
    public static var materializedExportCount: Int {
        exportMaterializations.withLock { $0 }
    }

    private static let exportMaterializations = OSAllocatedUnfairLock(initialState: 0)

    public func materializeUTF16Text() -> String {
        Self.exportMaterializations.withLock { $0 += 1 }
        DocumentTextExportStatistics.note(.built)
        if let snapshot {
            return snapshot.substring(utf16Offset: 0, length: snapshot.utf16Length)
        }
        return fallback
    }
}

/// Lets a benchmark see who turned a document into a string. Nothing observes it otherwise.
@_spi(Benchmarks) public enum DocumentTextExportStatistics {
    public enum Event: Sendable {
        /// ``TextView/materializedText(priority:)`` is about to build the shared text. The build runs in a
        /// task of its own, so only here is the caller that wanted the text on the stack.
        case sharedTextRequested
        /// A document was turned into a string: one per ``DocumentTextExport/materializedExportCount``.
        case built
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var observer: (@Sendable (Event) -> Void)?

    public static func setObserver(_ observer: (@Sendable (Event) -> Void)?) {
        lock.withLock { self.observer = observer }
    }

    static func note(_ event: Event) {
        lock.withLock { observer }?(event)
    }
}

/// A type similiar to UITextView with features commonly found in code editors.
///
/// `TextView` is a performant implementation of a text view with features such as showing line numbers, searching for text and replacing results, syntax highlighting, showing invisible characters and more.
///
/// The type does not subclass `UITextView` but its interface is kept close to `UITextView`.
///
/// When initially configuring the `TextView` with a theme, a language and the text to be shown, it is recommended to use the ``setState(_:addUndoAction:)`` function.
    /// The function takes an instance of ``TextViewState`` as input which can be created on a background queue to avoid blocking the main queue while doing the initial parse of a text.
    /// Pass ``SyntaxParsePolicy/deferred`` to skip the parse during `TextViewState` construction entirely: the text view paints immediately and highlights once the background parse finishes.
    /// Pass ``SyntaxParsePolicy/viewport`` to parse only the visible window so a large file does not build a full-document tree.
    open class TextView: EditorScrollView {
    /// Delegate to receive callbacks for events triggered by the editor.
    public weak var editorDelegate: TextViewDelegate?
    /// Optional handler invoked before default key handling. Return `true` to consume the event.
    public var keyDownHandler: ((NSEvent) -> Bool)?
    /// Hosts with composite documents can reject a move spanning different excerpts.
    public var allowsSyntaxSelectionMove: ((NSRange, NSRange) -> Bool)? {
        get { textInputView.allowsSyntaxSelectionMove }
        set { textInputView.allowsSyntaxSelectionMove = newValue }
    }

    /// Keystroke → action bindings. Defaults to ``Keymap/default_`` (Penumbra's historical
    /// shortcuts). Assign ``Keymap/intelliJ`` for an IntelliJ-style set.
    public var keymap: Keymap = .default_ {
        didSet { textInputView.keymap = keymap }
    }
    /// Whether a double-tap of bare Shift opens Quick Open. Defaults to `true` (Penumbra's
    /// historical trigger); hosts with a dedicated key for Go to File turn it off.
    public var doubleShiftOpensQuickOpen = true {
        didSet { textInputView.doubleShiftOpensQuickOpen = doubleShiftOpensQuickOpen }
    }
    /// Invoked for keymap actions the editor core does not perform itself (palette, LSP
    /// navigation, formatting, surround-with). Return `true` if handled. `EditorIntelligenceController`
    /// and the command-palette controller install handlers here.
    public var editorActionHandler: ((EditorActionID) -> Bool)?
    /// Called when a key bound to an action reaches no handler: the core does not own it,
    /// ``editorActionHandler`` and the key-down interceptors declined it, and the built-in
    /// fallback had nothing to do. The key is still swallowed, so it does not turn into text; this
    /// is the only trace of it. It cannot tell "no handler is installed" from "a handler found
    /// nothing to do" (Next Problem with no problems), so hosts should not beep on it.
    public var onUnhandledKeymapAction: ((EditorActionID) -> Void)? {
        didSet { textInputView.onUnhandledKeymapAction = onUnhandledKeymapAction }
    }
    /// Called when Escape was not consumed by the editor (block selection, extra carets,
    /// snippets). Return `true` to consume it. Hosts use this so Find in Files can take the
    /// keyboard back after a hit opened in the editor; interceptors still run first, so
    /// completion and hover keep the top of the Escape stack.
    public var onUnhandledEscape: (() -> Bool)? {
        didSet { textInputView.onUnhandledEscape = onUnhandledEscape }
    }
    private var keyDownInterceptors: [(NSEvent) -> Bool] = []

    /// Registers an additional key-down interceptor. Interceptors run after ``keyDownHandler``,
    /// in registration order; the first to return `true` consumes the event. Unlike assigning
    /// ``keyDownHandler`` this composes, so several features (completion, command palette) can
    /// each observe keys.
    public func addKeyDownInterceptor(_ interceptor: @escaping (NSEvent) -> Bool) {
        keyDownInterceptors.append(interceptor)
    }
    private var typingObservers: [(TextViewTypingEvent) -> Void] = []
    /// True while ``applyMirroredEdit(_:replacementText:)`` runs; keeps the edit from scrolling this view.
    private var isApplyingMirroredEdit = false

    /// Registers an observer called after each typed insertion or backward delete has been
    /// applied (``insertText(_:)``, ``deleteBackward()`` and their keyboard equivalents). Unlike
    /// ``TextViewDelegate/textView(_:shouldChangeTextIn:replacementText:)`` this also fires for
    /// auto-paired characters and needs no delegate, so several features can compose on it.
    public func addTypingObserver(_ observer: @escaping (TextViewTypingEvent) -> Void) {
        typingObservers.append(observer)
    }
    private var scrollObservers: [() -> Void] = []
    private var foldObservers: [() -> Void] = []
    private var contentChangeObservers: [(TextContentChange) -> Void] = []
    private var focusObservers: [(Bool) -> Void] = []

    /// Registers an observer called after every change to the text, whoever made it: typing,
    /// `replace`, undo and redo, a batch edit (once per replacement, in the order they were
    /// applied). It sees the same changes as
    /// ``TextViewDelegate/textView(_:didChangeContent:)`` without taking the delegate, so state
    /// kept as offsets or lines (Vim's marks) can follow the edits.
    public func addContentChangeObserver(_ observer: @escaping (TextContentChange) -> Void) {
        contentChangeObservers.append(observer)
    }

    /// Registers an observer called with true when the text view starts editing (takes focus)
    /// and false when it stops.
    public func addFocusObserver(_ observer: @escaping (Bool) -> Void) {
        focusObservers.append(observer)
    }

    /// Registers an observer called after the fold regions or the collapsed state changed. A fold
    /// scan lands asynchronously and moves lines without scrolling, so overlays anchored to lines
    /// (the diff viewer's ribbons) cannot rely on ``addScrollObserver(_:)`` alone.
    public func addFoldObserver(_ observer: @escaping () -> Void) {
        foldObservers.append(observer)
    }

    /// A fold scan is waiting or running, so the lines will move once it lands: a host that wants
    /// to scroll to a line waits for an event of ``addFoldObserver(_:)`` with this false.
    public var isFoldScanPending: Bool { textInputView.isFoldScanPending }
    /// True while a wheel or overlay-scroller drag is assigning `contentOffset`. Programmatic
    /// scrolls, including `scrollRangeToVisible`, leave it false.
    public internal(set) var isUserInitiatedScroll = false
    /// A click that moves the caret. Completion uses it to dismiss without consuming the click.
    public var onCaretRepositioningClick: (() -> Void)?

    /// Registers an observer called whenever the visible content scrolls (programmatic, animated
    /// or user scrolls). Overlays anchored to text use it to follow the text.
    public func addScrollObserver(_ observer: @escaping () -> Void) {
        scrollObservers.append(observer)
    }

    /// The caret rect for `location`, in this view's own (viewport) coordinates -- what a fixed
    /// overlay added with ``addFixedOverlaySubview(_:)`` needs to anchor a popup to the text.
    /// The caret rect for `location`, in the text content view's coordinate system.
    public func caretRect(at location: Int) -> CGRect {
        textInputView.caretRect(at: location)
    }

    /// The caret rect for `location`, in this view's own (viewport) coordinates — what a fixed
    /// overlay added with ``addFixedOverlaySubview(_:)`` needs to anchor a popup to the text.
    public func caretRectInViewport(at location: Int) -> CGRect {
        convert(caretRect(at: location), from: textInputView)
    }
    /// Whether the text view is in a state where the contents can be edited.
    public private(set) var isEditing = false {
        didSet {
            if isEditing != oldValue {
                textInputView.isEditing = isEditing
            }
        }
    }
    /// The text that the text view displays.
    public var text: String {
        get {
            textInputView.string as String
        }
        set {
            textInputView.string = newValue as NSString
            // Never mutate contentSize synchronously — Hextech assigns text from
            // updateNSView; scrolling document frame mid-pass aborts AppKit.
            hasPendingContentSizeUpdate = true
            setNeedsLayout()
        }
    }
    /// Whether the live buffer is a file-backed piece tree rather than a contiguous `NSMutableString`.
    public var isFileBacked: Bool {
        textInputView.isFileBacked
    }
    /// UTF-16 length of the document without materializing ``text``.
    public var documentLength: Int {
        textInputView.documentLength
    }
    /// Number of lines in the document (including a trailing empty line after a final newline).
    public var lineCount: Int {
        textInputView.lineManager.lineCount
    }

    func pieceTreeContentSnapshot() -> PieceTreeContentSnapshot? {
        textInputView.stringView.contentSnapshot()
    }

    /// Piece-tree metadata captured on the main actor; call ``DocumentTextExport/materializeUTF16Text()``
    /// from a background task to build the full string without blocking typing.
    public func exportDocumentText() -> DocumentTextExport {
        if let snapshot = pieceTreeContentSnapshot() {
            return DocumentTextExport(snapshot: snapshot, fallback: "")
        }
        return DocumentTextExport(snapshot: nil, fallback: text)
    }

    /// Past this many UTF-16 units a materialized text is not kept for the next caller: holding a
    /// copy of a very large file for as long as the buffer is idle costs more than building it again.
    static let maximumSharedMaterializedUnits = 4_000_000

    /// The document's text, built off the main actor from a snapshot taken now, with the content
    /// generation it describes; `nil` when the caller was cancelled while it waited.
    ///
    /// Everything that wants the buffer's text once typing pauses (diagnostics, the bulb, hover,
    /// run availability, auto-import, the name index) asks here, and the buffer is turned into a
    /// string once per generation, not once per feature: callers that ask while it is being built
    /// wait for that build, and callers that ask later for unchanged text (a caret move) get the
    /// string already built. A text past ``maximumSharedMaterializedUnits`` is built for its caller
    /// alone. Reading `text` instead copies the whole document on the main actor.
    public func materializedText(priority: TaskPriority = .utility) async -> (text: String, generation: UInt64)? {
        let generation = contentGeneration
        // Kept on the `StringView`, not here: `setState` can swap the text for another file's, whose
        // generation starts again from zero, and a cache that outlived its text would answer for it.
        let stringView = textInputView.stringView
        let task: Task<String, Never>
        if let shared = stringView.sharedMaterialization, shared.generation == generation {
            task = shared.task
        } else {
            DocumentTextExportStatistics.note(.sharedTextRequested)
            let export = exportDocumentText()
            task = Task.detached(priority: priority) { export.materializeUTF16Text() }
            stringView.sharedMaterialization = documentLength <= Self.maximumSharedMaterializedUnits ? (generation, task) : nil
        }
        let text = await task.value
        guard !Task.isCancelled else { return nil }
        return (text, generation)
    }

    /// Times the piece tree has been copied into a contiguous string. Stays at zero when a
    /// keystroke reads the buffer through a ranged snapshot.
    var pieceTreeMaterializeCount: Int {
        textInputView.stringView.materializeCount
    }

    /// ``pieceTreeMaterializeCount`` for a host's benchmarks and tests (`@_spi(Benchmarks) import
    /// Penumbra`): how many whole-buffer string copies the main actor has made of this document.
    @_spi(Benchmarks)
    public var pieceTreeMaterializeCountForBenchmarks: Int {
        pieceTreeMaterializeCount
    }

    /// Sendable document view for ``FindSearchEngine``. File-backed buffers return a piece-tree
    /// snapshot and do not materialize UTF-16.
    public func makeFindTextSource() -> any FindTextSource {
        if let snapshot = textInputView.stringView.contentSnapshot() {
            return snapshot
        }
        return StringFindTextSource(textInputView.string as String)
    }

    /// One hit of ``bufferTextMatches(for:limit:)``.
    public struct BufferTextMatch: Sendable, Equatable {
        public let range: NSRange
        /// Zero-based line of the match's start.
        public let lineNumber: Int
        /// The match's line, trimmed and cut to a bounded window around the match.
        public let preview: String
    }

    /// The first `limit` case-insensitive literal occurrences of `text`, in document order, for
    /// the palette's in-buffer search. The scan runs off the main actor over a ranged snapshot and
    /// stops at `limit`; the buffer is never copied into one string (`search(for:)` followed by
    /// `text` did both, per keystroke, and built every match, F20). Previews are cut at 400 units
    /// either side of the match, so a minified one-line file stays cheap.
    public func bufferTextMatches(for text: String, limit: Int) async -> [BufferTextMatch] {
        guard !text.isEmpty, limit > 0 else { return [] }
        let source = makeFindTextSource()
        let options = FindSearchOptions(query: text, matchCase: false)
        let hits: [(range: NSRange, preview: String)] = await runDetached(priority: .userInitiated) {
            var ranges: [NSRange] = []
            _ = FindSearchEngine.enumerateLiteralMatches(options: options, in: source) { found in
                ranges.append(found)
                return ranges.count < limit
            }
            let length = source.utf16Length
            return ranges.map { range in
                let from = max(0, range.location - 400)
                let to = min(length, NSMaxRange(range) + 400)
                let window = source.substring(utf16Offset: from, length: to - from) as NSString
                let local = NSRange(location: range.location - from, length: min(range.length, max(0, window.length - (range.location - from))))
                let line = window.lineRange(for: NSRange(location: min(local.location, window.length), length: 0))
                let lineEnd = max(line.location, NSMaxRange(line))
                let preview = window.substring(with: NSRange(location: line.location, length: lineEnd - line.location))
                return (range, preview.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return hits.map { hit in
            BufferTextMatch(
                range: hit.range,
                lineNumber: textLocation(at: hit.range.location)?.lineNumber ?? 0,
                preview: hit.preview
            )
        }
    }

    /// Bumped on every mutation of the live buffer. Hosts can compare this across tab switches
    /// to detect edits without reading ``text`` (which materializes file-backed documents).
    public var contentGeneration: UInt64 {
        textInputView.stringView.contentGeneration
    }

    /// Identifies the buffer the view is showing. It changes when ``setState(_:addUndoAction:)``
    /// swaps in another document, so with ``contentGeneration`` (which starts again from zero for
    /// the new buffer) it tells "this exact text" apart from another buffer's.
    public var stringViewObjectIdentifier: ObjectIdentifier {
        ObjectIdentifier(textInputView.stringView)
    }
    /// When false, the editor stays on screen but is skipped in the window key-view loop, so Tab
    /// from a covering overlay cannot land in the hidden caret.
    public var participatesInKeyViewLoop: Bool {
        get { textInputView.participatesInKeyViewLoop }
        set { textInputView.participatesInKeyViewLoop = newValue }
    }

    /// A Boolean value that indicates whether the text view is editable.
    ///
    /// Turning this off does not resign first responder or hide the caret. A read-only
    /// document (a JDK class, decompiled source) is still selectable, and
    /// ``NSWindow/makeFirstResponder(_:)`` does nothing when the text input is already
    /// first responder — ending the caret session here left it hidden for every document
    /// opened afterwards.
    public var isEditable = true {
        didSet {
            if !isApplyingLargeFileTier { requestedEditable = isEditable }
            if largeFileTier == .readOnly, isEditable {
                // A read-only large file stays read-only whatever the host sets (F25).
                isEditable = false
                return
            }
            guard isEditable != oldValue else {
                return
            }
            beginCaretSessionIfFocused()
        }
    }
    private var requestedEditable = true
    private var requestedLineFolding = false // what the host last asked for, kept while a tier overrides it
    private var isApplyingLargeFileTier = false

    /// The size tier of the open file (``LargeFilePolicy``). Above `.normal` code folding is off
    /// whatever the host sets, and at `.readOnly` the view is not editable. Going back to `.normal`
    /// restores what the host last asked for. Syntax highlighting is not switched here: a
    /// degraded document is opened without a language (``WorkbenchDocument/load(contentsOf:theme:lineHeightMultiplier:language:languageIdentifier:languageProvider:parsePolicy:io:encoding:largeFilePolicy:)``).
    public var largeFileTier: LargeFilePolicy.Tier = .normal {
        didSet {
            guard largeFileTier != oldValue else { return }
            isApplyingLargeFileTier = true
            defer { isApplyingLargeFileTier = false }
            if oldValue == .normal {
                requestedLineFolding = textInputView.isLineFoldingEnabled
                requestedEditable = isEditable
            }
            textInputView.isLineFoldingEnabled = requestedLineFolding && largeFileTier == .normal
            isEditable = requestedEditable && largeFileTier != .readOnly
        }
    }
    /// A Boolean value that indicates whether the text view is selectable.
    public var isSelectable = true {
        didSet {
            if isSelectable != oldValue {
                textInputView.isUserInteractionEnabled = isSelectable
                if !isSelectable && isEditing {
                    resignFirstResponder()
                    textInputView.clearSelection()
                    textInputViewDidEndEditing(textInputView)
                }
                // The editor may still be the window's first responder (turning selection off
                // does not always resign it), in which case nothing would start the caret again.
                beginCaretSessionIfFocused()
            }
        }
    }
    /// Colors and fonts to be used by the editor.
    public var theme: Theme {
        get {
            textInputView.theme
        }
        set {
            textInputView.theme = newValue
            if showsStickyLines {
                stickyLinesController.invalidate()
            }
            minimapView.applyTheme()
            scrollerOverlay.applyTheme()
            createdFindPanelController?.panelView.apply(theme: newValue)
        }
    }
    /// Returns the undo manager used by the text view.
    override public var undoManager: UndoManager? {
        textInputView.undoManager
    }
    /// Replaces undo and redo with the host's. While set, ``undoManager`` forwards `undo()`,
    /// `redo()`, `canUndo` and `canRedo` to it, so ⌘Z, the Edit menu and key interpreters all end
    /// up there, and the text view's own steps are never played back. For a view whose text is a
    /// projection of something else (Umbra's multibuffer shows excerpts of many files and reloads
    /// them as the files change, which a text-range undo stack cannot survive).
    public var undoOverride: TextUndoOverride? {
        get { textInputView.timedUndoManager.undoOverride }
        set { textInputView.timedUndoManager.undoOverride = newValue }
    }
    /// The color of the insertion point. This can be used to control the color of the caret.
    public var insertionPointColor: NSColor {
        get {
            textInputView.insertionPointColor
        }
        set {
            textInputView.insertionPointColor = newValue
        }
    }
    /// Bar, block, or underline. Defaults to a vertical bar. Does not change ``caretRect(at:)``.
    public var caretShape: CaretShape {
        get {
            textInputView.caretShape
        }
        set {
            textInputView.caretShape = newValue
        }
    }
    /// Whether the painted caret spans the full line height, including line spacing. On by
    /// default. Does not change ``caretRect(at:)`` or selection geometry.
    public var usesFullLineHeightCaret: Bool {
        get {
            textInputView.usesFullLineHeightCaret
        }
        set {
            textInputView.usesFullLineHeightCaret = newValue
        }
    }
    /// Seconds the pointer rests on a collapsed fold's chip before its preview opens. Defaults to 0.5.
    /// Hosts that show their own hover popups use the same value (`EditorIntelligenceController.tooltipDelay`).
    public var tooltipDelay: TimeInterval {
        get {
            textInputView.foldPreviewDelay
        }
        set {
            textInputView.foldPreviewDelay = max(newValue, 0)
        }
    }
    /// Whether the caret blinks. When off, the caret stays solid.
    public var caretBlinkingEnabled: Bool {
        get {
            textInputView.caretBlinkingEnabled
        }
        set {
            textInputView.caretBlinkingEnabled = newValue
        }
    }
    /// How long the caret stays visible, and then hidden, in a blink cycle. Defaults to 0.5 s;
    /// values are clamped to 0.1...2 s.
    public var caretBlinkInterval: TimeInterval {
        get {
            textInputView.caretBlinkInterval
        }
        set {
            textInputView.caretBlinkInterval = CaretAnimation.clampedBlinkInterval(newValue)
        }
    }
    /// Fade the caret in and out instead of switching it. Ignored when the system asks to reduce motion.
    public var smoothCaretBlinking: Bool {
        get {
            textInputView.smoothCaretBlinking
        }
        set {
            textInputView.smoothCaretBlinking = newValue
        }
    }
    /// Glide the caret to its new position instead of jumping. Ignored when the system asks to reduce motion.
    public var smoothCaretMovement: Bool {
        get {
            textInputView.smoothCaretMovement
        }
        set {
            textInputView.smoothCaretMovement = newValue
        }
    }
    /// The color of the selection bar. It is most common to set this to the same color as the color used for the insertion point.
    public var selectionBarColor: NSColor {
        get {
            textInputView.selectionBarColor
        }
        set {
            textInputView.selectionBarColor = newValue
        }
    }
    /// The color of the selection highlight. It is most common to set this to the same color as the color used for the insertion point.
    public var selectionHighlightColor: NSColor {
        get {
            textInputView.selectionHighlightColor
        }
        set {
            textInputView.selectionHighlightColor = newValue
        }
    }
    /// The current selection range of the text view.
    public var selectedRange: NSRange {
        get {
            if let selectedRange = textInputView.selection {
                return selectedRange
            } else {
                // UITextView returns the end of the document for the selectedRange by default.
                return NSRange(location: textInputView.documentLength, length: 0)
            }
        }
        set {
            textInputView.selectedTextRange = IndexedRange(newValue)
        }
    }
    /// All active selection ranges. Multiple zero-length ranges indicate multi-cursor mode.
    public var selectedRanges: [NSRange] {
        get {
            textInputView.selectedRanges
        }
        set {
            textInputView.selectedRanges = newValue
        }
    }
    /// Puts back carets saved earlier, dropping the ones the document has since shrunk past.
    func restoreSelectedRanges(_ ranges: [NSRange]) {
        let length = textInputView.string.length
        let valid = ranges.filter { $0.location >= 0 && $0.length >= 0 && $0.location + $0.length <= length }
        if !valid.isEmpty {
            selectedRanges = valid
        }
    }
    /// Whether the text view currently has multiple carets.
    public var isMultiCursorActive: Bool {
        textInputView.isMultiCursorActive
    }
    /// Collapses multiple carets down to the primary caret.
    public func collapseMultiSelectionToPrimary() {
        textInputView.collapseMultiSelectionToPrimary()
    }
    /// Adds a caret at the beginning of each line spanned by the current selection.
    public func addSelectionsOnEachLine() {
        textInputView.addSelectionsOnEachLine()
    }
    /// Adds a caret at the end of each line spanned by the current selection (the last line's caret
    /// stays at the selection's end when that comes first).
    public func addCaretsToLineEnds() {
        textInputView.addCaretsToLineEnds()
    }
    /// Selects the word at the caret, or adds the next matching occurrence to the selection (⌘D).
    /// Splits a multi-line selection into one selection per line, keeping each line's selected text.
    public func splitSelectionIntoLines() {
        textInputView.splitSelectionIntoLines()
    }

    /// Adds the closest occurrence of the selected text before the earliest selected one (selects the word under a caret first).
    public func selectPreviousOccurrence() {
        textInputView.selectPreviousOccurrence()
    }

    public func selectNextOccurrence() {
        textInputView.selectNextOccurrence()
    }
    /// Replaces the most recently added occurrence range with the next match after it, rather
    /// than appending (⌘K ⌘D) — skip a match you don't want without losing the ones already
    /// selected. No-op with fewer than two selected ranges.
    public func skipCurrentOccurrence() {
        textInputView.skipCurrentOccurrence()
    }
    /// Selects every occurrence of the current query in the document (⌘⇧L). If the selection is
    /// empty, the word under the caret becomes the query first.
    public func selectAllOccurrences() {
        textInputView.selectAllOccurrences()
    }
    /// Adds a new caret one visual line above the topmost caret (⌥⌘↑).
    public func addCaretAbove() {
        textInputView.addCaretAbove()
    }
    /// Adds a new caret one visual line below the bottommost caret (⌥⌘↓).
    public func addCaretBelow() {
        textInputView.addCaretBelow()
    }
    /// Steps the caret set back to what it was before the most recent additive multi-caret
    /// operation (⌘U) — e.g. undoes the last `selectNextOccurrence()`, `addCaretAbove()`, or
    /// Option-click. This is independent of the document's text undo stack.
    public func undoLastCaretChange() {
        textInputView.undoLastCaretChange()
    }
    /// Whether a column/block selection is currently active.
    public var isBlockSelectionActive: Bool {
        textInputView.blockSelectionController.isActive
    }
    /// Starts a column/block selection anchored at `point` (view coordinates).
    public func beginBlockSelection(at point: CGPoint) {
        textInputView.beginBlockSelection(at: point)
    }
    /// Extends the active block selection's far corner to `point` (view coordinates). Starts a
    /// new block selection at the current caret if one isn't already active.
    public func extendBlockSelection(to point: CGPoint) {
        textInputView.extendBlockSelection(to: point)
    }
    /// Ends block-selection mode without changing the current selection.
    public func endBlockSelection() {
        textInputView.endBlockSelection()
    }
    /// Whether sticky column (block) selection mode is on (⌘⇧8). While on, the block rectangle
    /// survives ordinary selection assignment and grows with plain arrow keys.
    public var isColumnSelectionModeEnabled: Bool {
        textInputView.blockSelectionController.isStickyModeEnabled
    }
    /// Toggles sticky column selection mode.
    public func toggleColumnSelectionMode() {
        textInputView.toggleColumnSelectionMode()
    }
    /// Replaces, at every selected range, the range beginning `relativeStartOffset` UTF-16 units
    /// from that selection's own start and extending `length` units — the same relative edit
    /// applied identically at every caret. Used to apply a completion (or similar) at every
    /// multi-cursor site once its replacement range relative to the primary caret is known.
    /// No-op when only one selection is active — callers should use `replace(_:withText:)` there.
    public func replaceAtAllSelections(relativeStartOffset: Int, length: Int, with text: String) {
        textInputView.replaceAtAllSelections(relativeStartOffset: relativeStartOffset, length: length, with: text)
    }
    /// The input assistant to use when configuring the keyboard's shortcuts bar.
    public override var inputAssistantItem: EditorTextInputAssistantItem {
        textInputView.inputAssistantItem
    }
    /// Returns a Boolean value indicating whether this object can become the first responder.
    var canBecomeFirstResponder: Bool {
        !textInputView.isFirstResponder && isEditable
    }
    /// The text view's background color.
    public override var backgroundColor: NSColor? {
        get {
            textInputView.backgroundColor
        }
        set {
            super.backgroundColor = newValue
            textInputView.backgroundColor = newValue
        }
    }
    /// The point at which the origin of the content view is offset from the origin of the scroll view.
    override public var contentOffset: CGPoint {
        get { super.contentOffset }
        set {
            let oldValue = super.contentOffset
            super.contentOffset = newValue
            textInputView.hasScrolledSinceSelectionChange = true
            guard newValue != oldValue else {
                return
            }
            textInputView.viewport = CGRect(origin: newValue, size: frame.size)
            textInputView.dismissFoldPreview()
            // Scroll-wheel updates contentOffset without going through AppKit's
            // layout pass — force line layout for the new viewport now or the
            // clip view reveals empty document space ("text disappears").
            textInputView.layoutIfNeeded()
            textInputView.ensureViewportSyntaxParse()
        }
    }
    /// Character pairs are used by the editor to automatically insert a trailing character when the user types the leading character.
    ///
    /// Common usages of this includes the \" character to surround strings and { } to surround a scope.
    public var characterPairs: [CharacterPair] {
        get {
            textInputView.characterPairs
        }
        set {
            textInputView.characterPairs = newValue
        }
    }
    /// Handlers that pre-process the Enter key, consulted before the built-in ones (block comments,
    /// string literals, brackets, indentation). The first to return an edit wins.
    ///
    /// The text view holds these strongly; avoid a delegate that also owns the text view.
    public var enterHandlerDelegates: [EnterHandlerDelegate] {
        get {
            textInputView.enterHandlerDelegates
        }
        set {
            textInputView.enterHandlerDelegates = newValue
        }
    }
    /// Enter after a `{` that nothing closes inserts the `}` on its own line, with the caret on
    /// the indented line between them (IntelliJ's "Insert pair '}'"). Defaults to `false`.
    ///
    /// Whether a `{` is closed is a bounded textual scan that skips comments and literals, so it
    /// works on code that does not parse.
    public var insertsClosingBraceOnEnter: Bool {
        get {
            textInputView.insertsClosingBraceOnEnter
        }
        set {
            textInputView.insertsClosingBraceOnEnter = newValue
        }
    }
    /// Enter inside a line comment (`//`, `///`, `#`, `--`, by the language) starts the next line with the same marker.
    /// Defaults to `false`.
    public var continuesLineCommentsOnEnter: Bool {
        get { textInputView.continuesLineCommentsOnEnter }
        set { textInputView.continuesLineCommentsOnEnter = newValue }
    }
    /// Enter on a Markdown list item or quote continues it (`- `, `1. `, `- [ ] `, `> `); on an empty item it ends
    /// the list. Set it for Markdown only. Defaults to `false`.
    public var continuesMarkdownListsOnEnter: Bool {
        get { textInputView.continuesMarkdownListsOnEnter }
        set { textInputView.continuesMarkdownListsOnEnter = newValue }
    }
    /// Pasting several lines at the start of an indented line re-indents them to that line (the block's own
    /// indentation is replaced by the caret's). Not applied inside strings or comments. Defaults to `false`.
    public var reindentsPastedText: Bool {
        get { textInputView.reindentsPastedText }
        set { textInputView.reindentsPastedText = newValue }
    }
    /// Tag-closing conveniences for markup: completing a start tag inserts its end tag, and `</`
    /// completes the innermost open element. Defaults to none. Set it for markup languages only.
    public var tagAutoClosing: TagAutoClosingOptions = []
    /// Lowercase names of elements that take no end tag, such as ``TagAutoClosingOptions/htmlVoidTagNames``
    /// for HTML. `nil` applies XML rules: names are case-sensitive and only `/>` ends an element.
    public var voidTagNames: Set<String>?
    /// Determines what should happen to the trailing component of a character pair when deleting the leading component. Defaults to `disabled` meaning that nothing will happen.
    public var characterPairTrailingComponentDeletionMode: CharacterPairTrailingComponentDeletionMode {
        get {
            textInputView.characterPairTrailingComponentDeletionMode
        }
        set {
            textInputView.characterPairTrailingComponentDeletionMode = newValue
        }
    }
    /// Enable to show line numbers in the gutter.
    public var showLineNumbers: Bool {
        get {
            textInputView.showLineNumbers
        }
        set {
            textInputView.showLineNumbers = newValue
        }
    }

    /// Labels shown inline in front of the text they point at (parameter names at call sites).
    ///
    /// Hints are display-only: they are not part of ``text``, are never selected, copied or
    /// undone, and they take a little horizontal room on their line. `InlayHint/utf16Offset` is
    /// the offset of the character a hint sits in front of; a hint at the very start of a line
    /// is not shown. Edits move the hints after them and drop the ones inside the edited range,
    /// and replacing the whole document (``setState(_:addUndoAction:)``) clears them.
    public var inlayHints: [InlayHint] {
        get {
            textInputView.inlayHints
        }
        set {
            textInputView.inlayHints = newValue
        }
    }

    /// Draws inlay hints in the editor font, one point smaller, instead of the system UI font two points
    /// smaller than the editor's. Both follow the editor's size. Colors come from ``Theme/inlayHintTextColor``
    /// and ``Theme/inlayHintBackgroundColor``.
    public var inlayHintsUseEditorFont: Bool {
        get {
            textInputView.inlayHintsUseEditorFont
        }
        set {
            textInputView.inlayHintsUseEditorFont = newValue
        }
    }

    /// Points added to the inlay hint font's size, so a user can make chips a little smaller or larger than
    /// the default (the editor's size less one or two points).
    public var inlayHintsSizeAdjustment: CGFloat {
        get { textInputView.inlayHintsSizeAdjustment }
        set { textInputView.inlayHintsSizeAdjustment = newValue }
    }

    /// A multiplier of the inlay chip background's opacity: 0 draws no background, 1 is the theme's.
    public var inlayHintsBackgroundOpacity: CGFloat {
        get { textInputView.inlayHintsBackgroundOpacity }
        set { textInputView.inlayHintsBackgroundOpacity = newValue }
    }

    /// The color family of inlay chip text (the theme's, fainter, or the accent color).
    public var inlayHintsForeground: InlayHintForeground {
        get { textInputView.inlayHintsForeground }
        set { textInputView.inlayHintsForeground = newValue }
    }

    /// Whether type hints (`: List<String>`) are colored apart from parameter names.
    public var inlayHintsDistinguishTypes: Bool {
        get { textInputView.inlayHintsDistinguishTypes }
        set { textInputView.inlayHintsDistinguishTypes = newValue }
    }

    /// Hints from a second source, shown together with ``inlayHints`` (hints at one offset are
    /// joined): a host can show, say, a debugger's variable values at line ends without replacing
    /// the parameter-name hints. They follow edits and are cleared with the document, like
    /// ``inlayHints``.
    public var supplementaryInlayHints: [InlayHint] {
        get { textInputView.supplementaryInlayHints }
        set { textInputView.supplementaryInlayHints = newValue }
    }

    /// The inline completion ghost text at the caret, drawn in the editor font with no
    /// chip. Kept separate from ``inlayHints``: setting or clearing it re-typesets only
    /// the caret's line. Display-only, like the hints.
    public var inlineCompletion: InlineCompletionPresentation? {
        get { textInputView.inlineCompletion }
        set { textInputView.inlineCompletion = newValue }
    }

    /// Re-syncs gutter visibility and line-number layout after wholesale state changes.
    public func refreshGutterChrome() {
        textInputView.refreshGutterChrome()
    }

    /// Icons shown in the gutter beside specific lines (e.g. run-test affordances).
    public var gutterDecorations: [GutterDecoration] {
        get { textInputView.gutterDecorations }
        set { textInputView.gutterDecorations = newValue }
    }

    /// Bookmarks drawn in the gutter beside the decorations (see ``GutterBookmark``). Replaced
    /// wholesale, like ``gutterDecorations``, and independent of them: whatever a host does with
    /// breakpoints and run buttons leaves the bookmarks alone.
    public var gutterBookmarks: [GutterBookmark] {
        get { textInputView.gutterBookmarks }
        set { textInputView.gutterBookmarks = newValue }
    }

    public func setGutterBookmarks(_ bookmarks: [GutterBookmark]) {
        gutterBookmarks = bookmarks
    }

    /// Called when the user clicks a bookmark's icon.
    public var gutterBookmarkHandler: ((GutterBookmark) -> Void)? {
        get { textInputView.gutterBookmarkHandler }
        set { textInputView.gutterBookmarkHandler = newValue }
    }

    /// Called after an edit that adds or removes line breaks moved or dropped bookmarks (one on a
    /// deleted line is dropped), with all of them, so the host can keep its record in step.
    public var gutterBookmarksDidMove: (([GutterBookmark]) -> Void)? {
        get { textInputView.gutterBookmarksDidMove }
        set { textInputView.gutterBookmarksDidMove = newValue }
    }

    /// Called when the user clicks a gutter decoration; the argument is the 1-based line number.
    public var gutterDecorationHandler: ((Int) -> Void)? {
        get { textInputView.gutterDecorationHandler }
        set { textInputView.gutterDecorationHandler = newValue }
    }

    public func setGutterDecorations(_ decorations: [GutterDecoration]) {
        gutterDecorations = decorations
    }

    /// Called for a click in the line-number column, or in the decoration column where there is no
    /// decoration. Return `true` when handled; otherwise the click places the caret as usual. A
    /// plain click is reported on mouse-up and only when the mouse didn't drag (a drag still
    /// selects lines); a right click or Control-click is reported at once with `isSecondary`.
    /// Setting a handler is what makes line-number clicks reportable.
    public var gutterLineClickHandler: ((GutterLineClick) -> Bool)? {
        get { textInputView.gutterLineClickHandler }
        set { textInputView.gutterLineClickHandler = newValue }
    }

    /// Called after an edit that adds or removes line breaks moved or dropped decorations (a
    /// decoration on a deleted line is dropped), with all of them, so the host can keep its own
    /// record of their lines (breakpoints) in step.
    public var gutterDecorationsDidMove: (([GutterDecoration]) -> Void)? {
        get { textInputView.gutterDecorationsDidMove }
        set { textInputView.gutterDecorationsDidMove = newValue }
    }

    /// Keeps the gutter's decoration column while there are no decorations, so the text doesn't
    /// move sideways when the first one is added.
    public var alwaysShowGutterDecorationColumn: Bool {
        get { textInputView.alwaysShowGutterDecorationColumn }
        set { textInputView.alwaysShowGutterDecorationColumn = newValue }
    }

    func makeContextMenuForTesting(at location: Int?) -> NSMenu {
        textInputView.makeContextMenu(at: location)
    }

    /// Items appended, after a separator, to the editor's context menu each time it opens.
    public var contextMenuItemsProvider: ((EditorContextMenuContext) -> [NSMenuItem])? {
        get { textInputView.contextMenuItemsProvider }
        set { textInputView.contextMenuItemsProvider = newValue }
    }

    /// Full-width bands behind whole lines, for example a diff's added and removed lines. Bands
    /// must not overlap. They follow line insertions and removals until the host replaces them,
    /// and are cleared by ``setState(_:addUndoAction:)``. Painting costs the visible rows only.
    public var lineBackgrounds: [LineBackground] {
        get { textInputView.lineBackgrounds }
        set { textInputView.lineBackgrounds = newValue }
    }

    /// Top of 1-based `line` in the text content's coordinates (see ``caretRect(at:)``), folds
    /// included. Past the last line it is the bottom of the document's last line.
    public func yPosition(ofLine line: Int) -> CGFloat {
        textInputView.yPosition(ofRow: line - 1)
    }

    /// The 1-based line at `y` in the text content's coordinates, clamped to the document.
    public func line(atYPosition y: CGFloat) -> Int {
        textInputView.row(atYPosition: y) + 1
    }

    /// Replaces the language's fold regions with the ones `provider` reports, for a host that knows
    /// them itself (a diff viewer folding unchanged lines). Folding must be enabled
    /// (``isLineFoldingEnabled``) for them to show. `nil` goes back to the language's regions.
    public var foldingProviderOverride: FoldingProviding? {
        get { textInputView.foldingProviderOverride }
        set { textInputView.foldingProviderOverride = newValue }
    }

    /// The fold regions the editor has now: the 0-based row of each one's header line and whether
    /// it is collapsed, in document order. Empty until the first scan lands. A host that keeps
    /// its own record of what is folded (a multibuffer remembers which excerpts the user
    /// collapsed) reads it when ``addFoldObserver(_:)`` fires.
    public var foldRegionStates: [(headerRow: Int, isCollapsed: Bool)] {
        textInputView.foldRegionStates
    }

    /// Collapses (`true`) or expands (`false`) the fold regions whose header line is at each
    /// 0-based row, as one change that ``addFoldObserver(_:)`` hears once. Rows without a region
    /// are ignored. A document swap (``setState(_:addUndoAction:)``) does not reset the folds the
    /// editor had, so a host that lays a text out again and wants particular folds reads
    /// ``foldRegionStates`` once the scan has landed (``isFoldScanPending`` false) and corrects
    /// the difference with this.
    public func setFoldRegionStates(_ collapsedByHeaderRow: [Int: Bool]) {
        textInputView.setFoldRegionStates(collapsedByHeaderRow)
    }

    /// Icons in the line-marker column, between the line numbers and the folding ribbon (for
    /// example "overrides a method"). The column is only shown while there are markers. Markers
    /// follow line insertions and removals until the host replaces them, and are cleared by
    /// ``setState(_:addUndoAction:)``.
    public var lineMarkers: [GutterLineMarker] {
        get { textInputView.lineMarkers }
        set { textInputView.lineMarkers = newValue }
    }

    /// Called when the user clicks a line marker, with the icon's rect in window coordinates.
    public var lineMarkerHandler: ((GutterLineMarker, CGRect) -> Void)? {
        get { textInputView.lineMarkerHandler }
        set { textInputView.lineMarkerHandler = newValue }
    }

    /// Called when the user clicks a mark of the change stripe (``showsGutterChangeStripe``). Penumbra does not know
    /// what a hunk offers: the host answers with its own popover, menu or navigation. A click on the gap between
    /// marks does nothing, and the stripe never takes part in line selection.
    public var gutterChangeClickHandler: ((GutterChangeClick) -> Void)? {
        get { textInputView.gutterChangeClickHandler }
        set { textInputView.gutterChangeClickHandler = newValue }
    }

    /// Slots (icons per line, at most two) the line-marker column keeps while there are fewer
    /// markers, so the text does not move sideways when markers that are computed later arrive.
    public static var maximumLineMarkerSlots: Int { GutterLineMarkerView.maximumSlots }

    public var reservedLineMarkerSlots: Int {
        get { textInputView.reservedLineMarkerSlots }
        set { textInputView.reservedLineMarkerSlots = newValue }
    }

    public func setLineMarkers(_ markers: [GutterLineMarker]) {
        lineMarkers = markers
    }

    /// Whether the annotation column is showing.
    public var hasGutterAnnotations: Bool {
        textInputView.hasGutterAnnotations
    }

    /// Fills the display-only annotation column between the gutter decorations and the line
    /// numbers, for example with version-control blame. `annotations[0]` belongs to line 1 and
    /// `nil` leaves a line blank; consecutive lines with the same ``GutterAnnotation/id`` show
    /// their text once. The annotations follow edits: a line an edit touched, and every line it
    /// adds, shows `edited` (or stays blank when that is `nil`) until the host sends fresh
    /// annotations. Passing an empty array hides the column, and
    /// ``setState(_:addUndoAction:)`` clears it. Drawing is bounded by the visible rows.
    public func setGutterAnnotations(_ annotations: [GutterAnnotation?], edited: GutterAnnotation? = nil) {
        textInputView.setGutterAnnotations(annotations, edited: edited)
    }

    /// Called for a click on an annotated row of the annotation column (a right click or
    /// Control-click has `isSecondary`). Return `true` when handled; otherwise the click goes on as
    /// if the column were not interactive. Setting a handler gives the column a pointing-hand cursor.
    public var gutterAnnotationClickHandler: ((GutterAnnotationClick) -> Bool)? {
        get { textInputView.gutterAnnotationClickHandler }
        set { textInputView.gutterAnnotationClickHandler = newValue }
    }

    /// Called once when the pointer moves onto an annotation (not on every move), and with `nil`
    /// when it leaves the column, the rows scroll from under it or the annotations are replaced.
    /// While a handler is set the column shows no tooltip of its own, so the host can present its
    /// own (``GutterAnnotationClick/rect`` anchors a popover).
    public var gutterAnnotationHoverHandler: ((GutterAnnotationClick?) -> Void)? {
        get { textInputView.gutterAnnotationHoverHandler }
        set { textInputView.gutterAnnotationHoverHandler = newValue }
    }

    /// Draws the rows of the annotation with this ``GutterAnnotation/id`` highlighted (a host marks
    /// the lines of the commit it is describing); `nil` clears it. Repaints only: no layout.
    public var highlightedGutterAnnotationID: Int? {
        get { textInputView.highlightedGutterAnnotationID }
        set { textInputView.highlightedGutterAnnotationID = newValue }
    }

    /// Test hook: the width of the line-number column.
    var lineNumberColumnWidthForTesting: CGFloat {
        textInputView.lineNumberColumnWidthForTesting
    }

    /// Test hook: the annotation shown for a 0-based row.
    func gutterAnnotationForTesting(atRow row: Int) -> GutterAnnotation? {
        textInputView.gutterAnnotation(atRow: row)
    }

    /// Hides the annotation column.
    public func clearGutterAnnotations() {
        textInputView.clearGutterAnnotations()
    }

    /// Reserves the change stripe beside the line numbers, including while the file is clean, so
    /// the text does not jump when the first change arrives. Off by default. The host decides
    /// which lines changed; this view only draws them.
    public var showsGutterChangeStripe: Bool {
        get { textInputView.showsGutterChangeStripe }
        set { textInputView.showsGutterChangeStripe = newValue }
    }

    /// The spans the change stripe is drawing. Setting them replaces whatever an edit had marked.
    public var gutterChanges: [GutterChange] {
        get { textInputView.gutterChanges }
        set { setGutterChanges(newValue) }
    }

    /// Replaces the change stripe. `changes` are coalesced. ``setState(_:addUndoAction:)`` clears
    /// them; ``showsGutterChangeStripe`` is left as the host set it. Drawing is bounded by the
    /// visible rows.
    public func setGutterChanges(_ changes: [GutterChange]) {
        textInputView.setGutterChanges(changes)
    }

    /// Removes every change mark. The column stays reserved while ``showsGutterChangeStripe`` is on.
    public func clearGutterChanges() {
        textInputView.clearGutterChanges()
    }

    /// Whether code folding is enabled. When on, a folding ribbon is shown in the gutter (using
    /// indentation to determine foldable regions) and collapsed regions are hidden — their lines
    /// simply take up zero height, so scrolling and hit-testing already skip them for free — with
    /// the header line of a collapsed region showing a "⋯" placeholder. Off by default.
    /// Whether ⌘←/→ and Home/End use IntelliJ's Smart Home: the caret goes to the first
    /// non-whitespace character before column 0 (pressing again toggles), and to the end of the
    /// code before any trailing whitespace. When off they go straight to the row boundary.
    /// On by default.
    public var isSmartHomeEnabled: Bool {
        get {
            textInputView.isSmartHomeEnabled
        }
        set {
            textInputView.isSmartHomeEnabled = newValue
        }
    }
    /// Whether ⌥←/→, ⌥⇧←/→ and ⌥⌫/⌦ also stop at camel-case humps (`get|HTTP|Response`)
    /// and underscores. Off by default, like IntelliJ's "Honor CamelHumps words" setting.
    public var isCamelHumpsNavigationEnabled: Bool {
        get {
            textInputView.isCamelHumpsNavigationEnabled
        }
        set {
            textInputView.isCamelHumpsNavigationEnabled = newValue
        }
    }
    public var isLineFoldingEnabled: Bool {
        get {
            textInputView.isLineFoldingEnabled
        }
        set {
            requestedLineFolding = newValue
            textInputView.isLineFoldingEnabled = newValue && largeFileTier == .normal
        }
    }
    /// Whether Focus Mode is enabled. When on, the sentence or paragraph (see
    /// ``focusGranularity``) containing the caret — or touched by the selection, with multiple
    /// cursors each keeping their own unit lit — stays at full opacity, while the rest of the
    /// document dims to ``unfocusedTextAlpha``. Off by default.
    public var isFocusModeEnabled: Bool {
        get {
            textInputView.isFocusModeEnabled
        }
        set {
            textInputView.isFocusModeEnabled = newValue
            updateChromeFadeEnabled()
        }
    }
    /// The unit of text Focus Mode keeps focused. Defaults to ``FocusGranularity/paragraph``.
    public var focusGranularity: FocusGranularity {
        get {
            textInputView.focusGranularity
        }
        set {
            textInputView.focusGranularity = newValue
        }
    }
    /// Opacity applied to text outside the focused range while ``isFocusModeEnabled`` is on.
    /// Clamped to `0...1`. Defaults to `0.35`.
    public var unfocusedTextAlpha: CGFloat {
        get {
            textInputView.unfocusedTextAlpha
        }
        set {
            textInputView.unfocusedTextAlpha = newValue
        }
    }
    /// The document ranges Focus Mode currently keeps at full opacity. Empty when
    /// ``isFocusModeEnabled`` is off or the caret sits on a blank line.
    public var focusedRanges: [NSRange] {
        textInputView.focusedRanges
    }
    /// Whether typewriter scrolling is enabled.
    ///
    /// When on (and ``isAutomaticScrollEnabled`` is also on), the vertical center of the line
    /// containing the primary caret stays pinned at ``typewriterAnchorFraction`` of the
    /// viewport while you type or move the caret — the document scrolls beneath it instead of
    /// the caret drifting. Non-empty selections and ``scrollRangeToVisible(_:)`` calls keep
    /// standard minimum-reveal scrolling. Manual scrolling suspends anchoring until the next
    /// key press. Off by default.
    public var isTypewriterScrollingEnabled = false {
        didSet {
            guard isTypewriterScrollingEnabled != oldValue else {
                return
            }
            if !isTypewriterScrollingEnabled {
                isTypewriterScrollingSuspendedByUser = false
            }
            applyEffectiveTextContainerInset()
            hasPendingContentSizeUpdate = true
            setNeedsLayout()
            handleContentSizeUpdateIfNeeded()
            reanchorTypewriterCaretIfNeeded()
        }
    }
    /// The vertical fraction of the viewport (`0` = top, `1` = bottom) where the active line's
    /// center is pinned while ``isTypewriterScrollingEnabled`` is on. Clamped to `0...1`.
    /// Defaults to `0.5` (vertical center). Changing this value also increases bottom
    /// overscroll so the last line can still reach the anchor.
    public var typewriterAnchorFraction: CGFloat = 0.5 {
        didSet {
            let clamped = min(max(typewriterAnchorFraction, 0), 1)
            if clamped != typewriterAnchorFraction {
                typewriterAnchorFraction = clamped
                return
            }
            guard typewriterAnchorFraction != oldValue else {
                return
            }
            applyEffectiveTextContainerInset()
            hasPendingContentSizeUpdate = true
            setNeedsLayout()
            handleContentSizeUpdateIfNeeded()
            reanchorTypewriterCaretIfNeeded()
        }
    }
    /// Enables distraction-free chrome fading. Typing hides editor chrome; mouse movement or an
    /// idle pause restores it. Host-owned chrome is coordinated through ``TextViewDelegate``.
    public var isDistractionFreeModeEnabled: Bool {
        get {
            distractionFreePreference
        }
        set {
            distractionFreePreference = newValue
            updateChromeFadeEnabled()
        }
    }
    /// When on alongside ``isFocusModeEnabled``, typing fades host-owned chrome (the toolbar,
    /// status bar and sidebars, via ``TextViewDelegate``) in and out with the distraction-free
    /// timing, while the editor's own gutter, minimap, find panel and sticky lines stay visible.
    /// Off by default.
    public var focusModeHidesChrome = false {
        didSet {
            guard focusModeHidesChrome != oldValue else {
                return
            }
            updateChromeFadeEnabled()
        }
    }
    /// The distraction-free preference, kept apart from the controller's enabled state so Focus
    /// Mode can drive host-chrome fading without hiding the editor's own chrome.
    private var distractionFreePreference = false
    /// The chrome-fade controller runs while Distraction Free is on, or while Focus Mode is on
    /// with ``focusModeHidesChrome``. Turning the last one off restores chrome through the
    /// controller's own reset.
    private func updateChromeFadeEnabled() {
        let enabled =
            distractionFreePreference || (textInputView.isFocusModeEnabled && focusModeHidesChrome)
        if enabled, enabled == distractionFreeController.isEnabled {
            distractionFreeController.resyncChromeVisible()
        }
        distractionFreeController.isEnabled = enabled
    }
    /// Delay after the last key event before hidden chrome returns. Defaults to 1.5 seconds.
    public var distractionFreeIdleDelay: TimeInterval {
        get {
            distractionFreeController.idleDelay
        }
        set {
            distractionFreeController.idleDelay = max(newValue, 0)
        }
    }
    /// Duration of chrome opacity transitions. Defaults to 0.3 seconds.
    public var distractionFreeFadeDuration: TimeInterval {
        get {
            distractionFreeController.fadeDuration
        }
        set {
            distractionFreeController.fadeDuration = max(newValue, 0)
        }
    }
    /// Whether distraction-free chrome is currently visible.
    public var isDistractionFreeChromeVisible: Bool {
        distractionFreeController.isChromeVisible
    }
    /// Pairs used to highlight matching delimiters. A nil value follows the insertion pairs.
    public var bracketHighlightPairs: [CharacterPair]? {
        get { textInputView.bracketHighlightPairs }
        set { textInputView.bracketHighlightPairs = newValue }
    }

    /// The foreground color currently typeset for a visible character.
    @_spi(Audit)
    public func displayedForegroundColor(at location: Int) -> NSColor? {
        textInputView.displayedForegroundColor(at: location)
    }

    /// The font currently typeset for a visible character.
    @_spi(Audit)
    public func displayedFont(at location: Int) -> NSFont? {
        textInputView.displayedFont(at: location)
    }

    /// The height currently typeset for the line containing a visible character.
    @_spi(Audit)
    public func displayedLineHeight(at location: Int) -> CGFloat {
        textInputView.displayedLineHeight(at: location)
    }

    /// Manages grouped text emphases such as find matches, bracket pairs, and diagnostics.
    public var emphasisManager: EmphasisManager {
        textInputView.emphasisManager
    }
    /// When set, matching bracket pairs are emphasized as the caret moves.
    public var bracketPairEmphasis: BracketPairEmphasis? {
        get {
            textInputView.bracketPairEmphasis
        }
        set {
            textInputView.bracketPairEmphasis = newValue
        }
    }
    /// Whether the built-in find panel is visible.
    public var isFindPanelVisible: Bool {
        createdFindPanelController?.isVisible ?? false
    }
    /// Diagnostic ranges rendered as squiggly underlines in the text view.
    public var diagnostics: [TextViewDiagnostic] {
        get {
            textInputView.diagnostics
        }
        set {
            textInputView.diagnostics = newValue
            errorStripeController.setDiagnostics(newValue)
        }
    }
    /// The diagnostics whose range covers `location` (a zero-length one counts at its own offset),
    /// most severe first. Drives the hover tooltip and Show Error Description.
    public func diagnostics(at location: Int) -> [TextViewDiagnostic] {
        diagnostics
            .filter { diagnostic in
                let range = diagnostic.range
                return range.length == 0 ? location == range.location : (location >= range.location && location < NSMaxRange(range))
            }
            .sorted { $0.severity.stripeRank > $1.severity.stripeRank }
    }
    /// Draws a tick for every diagnostic along the trailing edge, positioned by where it sits in
    /// the document (IntelliJ's error stripe). It sits over the minimap and under the scrollers and
    /// never takes mouse events. Off by default.
    public var showsErrorStripe = false {
        didSet {
            if showsErrorStripe != oldValue {
                errorStripeController.isEnabled = showsErrorStripe
                setNeedsLayout()
            }
        }
    }
    /// Shortest tick on the error stripe, in points (IntelliJ's "Error stripe mark minimum height").
    public var errorStripeMinimumMarkHeight: CGFloat = 2 {
        didSet {
            errorStripeController.view.minimumMarkHeight = errorStripeMinimumMarkHeight
        }
    }
    /// Enable to show highlight the selected lines. The selection is only shown in the gutter when multiple lines are selected.
    public var lineSelectionDisplayType: LineSelectionDisplayType {
        get {
            textInputView.lineSelectionDisplayType
        }
        set {
            textInputView.lineSelectionDisplayType = newValue
        }
    }
    /// The text view renders invisible tabs when enabled. The `tabsSymbol` is used to render tabs.
    public var showTabs: Bool {
        get {
            textInputView.showTabs
        }
        set {
            textInputView.showTabs = newValue
        }
    }
    /// The text view renders invisible spaces when enabled.
    ///
    /// he `spaceSymbol` is used to render spaces.
    public var showSpaces: Bool {
        get {
            textInputView.showSpaces
        }
        set {
            textInputView.showSpaces = newValue
        }
    }
    /// The text view renders invisible spaces when enabled.
    ///
    /// The `nonBreakingSpaceSymbol` is used to render spaces.
    public var showNonBreakingSpaces: Bool {
        get {
            textInputView.showNonBreakingSpaces
        }
        set {
            textInputView.showNonBreakingSpaces = newValue
        }
    }
    /// The text view renders invisible line breaks when enabled.
    ///
    /// The `lineBreakSymbol` is used to render line breaks.
    public var showLineBreaks: Bool {
        get {
            textInputView.showLineBreaks
        }
        set {
            textInputView.showLineBreaks = newValue
        }
    }
    /// The text view renders invisible soft line breaks when enabled.
    ///
    /// The `softLineBreakSymbol` is used to render line breaks. These line breaks are typically represented by the U+2028 unicode character. Penumbra does not provide any key commands for inserting these but supports rendering them.
    public var showSoftLineBreaks: Bool {
        get {
            textInputView.showSoftLineBreaks
        }
        set {
            textInputView.showSoftLineBreaks = newValue
        }
    }
    /// Symbol used to display tabs.
    ///
    /// The value is only used when invisible tab characters is enabled. The default is ▸.
    ///
    /// Common characters for this symbol include ▸, ⇥, ➜, ➞, and ❯.
    public var tabSymbol: String {
        get {
            textInputView.tabSymbol
        }
        set {
            textInputView.tabSymbol = newValue
        }
    }
    /// Symbol used to display spaces.
    ///
    /// The value is only used when showing invisible space characters is enabled. The default is ·.
    ///
    /// Common characters for this symbol include ·, •, and _.
    public var spaceSymbol: String {
        get {
            textInputView.spaceSymbol
        }
        set {
            textInputView.spaceSymbol = newValue
        }
    }
    /// Symbol used to display non-breaking spaces.
    ///
    /// The value is only used when showing invisible space characters is enabled. The default is ·.
    ///
    /// Common characters for this symbol include ·, •, and _.
    public var nonBreakingSpaceSymbol: String {
        get {
            textInputView.nonBreakingSpaceSymbol
        }
        set {
            textInputView.nonBreakingSpaceSymbol = newValue
        }
    }
    /// Symbol used to display line break.
    ///
    /// The value is only used when showing invisible line break characters is enabled. The default is ¬.
    ///
    /// Common characters for this symbol include ¬, ↵, ↲, ⤶, and ¶.
    public var lineBreakSymbol: String {
        get {
            textInputView.lineBreakSymbol
        }
        set {
            textInputView.lineBreakSymbol = newValue
        }
    }
    /// Symbol used to display soft line breaks.
    ///
    /// The value is only used when showing invisible soft line break characters is enabled. The default is ¬.
    ///
    /// Common characters for this symbol include ¬, ↵, ↲, ⤶, and ¶.
    public var softLineBreakSymbol: String {
        get {
            textInputView.softLineBreakSymbol
        }
        set {
            textInputView.softLineBreakSymbol = newValue
        }
    }
    /// The strategy used when indenting text.
    public var indentStrategy: IndentStrategy {
        get {
            textInputView.indentStrategy
        }
        set {
            textInputView.indentStrategy = newValue
        }
    }
    /// The amount of padding before the line numbers inside the gutter.
    public var gutterLeadingPadding: CGFloat {
        get {
            textInputView.gutterLeadingPadding
        }
        set {
            textInputView.gutterLeadingPadding = newValue
        }
    }
    /// The amount of padding after the line numbers inside the gutter.
    public var gutterTrailingPadding: CGFloat {
        get {
            textInputView.gutterTrailingPadding
        }
        set {
            textInputView.gutterTrailingPadding = newValue
        }
    }
    /// The minimum amount of characters to use for width calculation inside the gutter.
    public var gutterMinimumCharacterCount: Int {
        get {
            textInputView.gutterMinimumCharacterCount
        }
        set {
            textInputView.gutterMinimumCharacterCount = newValue
        }
    }
    /// The amount of spacing surrounding the lines.
    public var textContainerInset: NSEdgeInsets {
        get {
            configuredTextContainerInset
        }
        set {
            configuredTextContainerInset = newValue
            applyEffectiveTextContainerInset()
        }
    }
    /// When line wrapping is disabled, users can scroll the text view horizontally to see the entire line.
    ///
    /// Line wrapping is enabled by default.
    public var isLineWrappingEnabled: Bool {
        get {
            textInputView.isLineWrappingEnabled
        }
        set {
            textInputView.isLineWrappingEnabled = newValue
        }
    }
    /// Line break mode for text view. The default value is .byWordWrapping meaning that wrapping occurs on word boundaries.
    public var lineBreakMode: LineBreakMode {
        get {
            textInputView.lineBreakMode
        }
        set {
            textInputView.lineBreakMode = newValue
        }
    }
    /// Width of the gutter.
    public var gutterWidth: CGFloat {
        textInputView.gutterWidth
    }
    /// The line-height multiplier a text view starts with. ``TextViewState`` sizes its line index
    /// with it too, so unmeasured lines already have the height they get once laid out.
    nonisolated public static let defaultLineHeightMultiplier: CGFloat = 1.2
    /// The line-height is multiplied with the value.
    public var lineHeightMultiplier: CGFloat {
        get {
            textInputView.lineHeightMultiplier
        }
        set {
            textInputView.lineHeightMultiplier = newValue
        }
    }
    /// The number of points by which to adjust kern. The default value is 0 meaning that kerning is disabled.
    public var kern: CGFloat {
        get {
            textInputView.kern
        }
        set {
            textInputView.kern = newValue
        }
    }
    /// The text view shows a page guide when enabled. Use `pageGuideColumn` to specify the location of the page guide.
    public var showPageGuide: Bool {
        get {
            textInputView.showPageGuide
        }
        set {
            textInputView.showPageGuide = newValue
        }
    }
    /// Specifies the location of the page guide. Use `showPageGuide` to specify if the page guide should be shown.
    public var pageGuideColumn: Int {
        get {
            textInputView.pageGuideColumn
        }
        set {
            textInputView.pageGuideColumn = newValue
        }
    }
    /// Automatically scrolls the text view to show the caret when typing or moving the caret.
    ///
    /// When ``isTypewriterScrollingEnabled`` is also on, caret scrolling uses typewriter
    /// anchoring (pin the active line at ``typewriterAnchorFraction``) instead of scrolling
    /// only when the caret leaves the viewport.
    public var isAutomaticScrollEnabled = true {
        didSet {
            guard isAutomaticScrollEnabled != oldValue else {
                return
            }
            reanchorTypewriterCaretIfNeeded()
        }
    }
    /// Amount of overscroll to add in the vertical direction.
    ///
    /// The overscroll is a factor of the scrollable area height and will not take into account any insets. 0 means no overscroll and 1 means an amount equal to the height of the text view. Detaults to 0.
    public var verticalOverscrollFactor: CGFloat = 0 {
        didSet {
            if verticalOverscrollFactor != oldValue {
                hasPendingContentSizeUpdate = true
                handleContentSizeUpdateIfNeeded()
            }
        }
    }
    /// Extra scrollable space, in points, below the last line so the end of the document can be
    /// scrolled away from the bottom edge. It does not add to ``verticalOverscrollFactor`` or
    /// typewriter overscroll; the larger of them wins. 0 turns it off. Defaults to 100.
    public var bottomScrollPadding: CGFloat = 100 {
        didSet {
            if bottomScrollPadding != oldValue {
                hasPendingContentSizeUpdate = true
                handleContentSizeUpdateIfNeeded()
            }
        }
    }
    /// Amount of overscroll to add in the horizontal direction.
    ///
    /// The overscroll is a factor of the scrollable area height and will not take into account any insets or the width of the gutter. 0 means no overscroll and 1 means an amount equal to the width of the text view. Detaults to 0.
    public var horizontalOverscrollFactor: CGFloat = 0 {
        didSet {
            if horizontalOverscrollFactor != oldValue {
                hasPendingContentSizeUpdate = true
                handleContentSizeUpdateIfNeeded()
            }
        }
    }
    /// Ranges in the text to be highlighted. The color defined by the background will be drawen behind the text.
    public var highlightedRanges: [HighlightedRange] {
        get {
            textInputView.highlightedRanges
        }
        set {
            textInputView.highlightedRanges = newValue
            highlightNavigationController.highlightedRanges = newValue
        }
    }
    /// Wheter the text view should loop when navigating through highlighted ranges using `selectPreviousHighlightedRange` or `selectNextHighlightedRange` on the text view.
    public var highlightedRangeLoopingMode: HighlightedRangeLoopingMode {
        get {
            if highlightNavigationController.loopRanges {
                return .enabled
            } else {
                return .disabled
            }
        }
        set {
            switch newValue {
            case .enabled:
                highlightNavigationController.loopRanges = true
            case .disabled:
                highlightNavigationController.loopRanges = false
            }
        }
    }
    /// Line endings to use when inserting a line break.
    ///
    /// The value only affects new line breaks inserted in the text view and changing this value does not change the line endings of the text in the text view.
    /// ``TextView/setState(_:addUndoAction:)`` sets it to the state's ``TextViewState/detectedLineEndings``, or to ``defaultLineEndings`` when the text has no line break.
    ///
    /// The TextView will only update the line endings when text is modified through an external event, such as when the user typing on the keyboard, when the user is replacing selected text, and when pasting text into the text view. In all other cases, you should make sure that the text provided to the text view uses the desired line endings. This includes when calling ``TextView/replaceText(in:)``.
    public var lineEndings: LineEnding {
        get {
            textInputView.lineEndings
        }
        set {
            textInputView.lineEndings = newValue
        }
    }
    /// Line endings ``TextView/setState(_:addUndoAction:)`` applies when the new text has no line break to detect them from. Defaults to Unix (LF).
    public var defaultLineEndings: LineEnding {
        get {
            textInputView.defaultLineEndings
        }
        set {
            textInputView.defaultLineEndings = newValue
        }
    }
    /// When enabled the text view will present a menu with actions actions such as Copy and Replace after navigating to a highlighted range.
    public var showMenuAfterNavigatingToHighlightedRange = true

    /// Whether a miniature overview of the document is shown along the trailing edge of the
    /// text view. Off by default.
    public var showMinimap = false {
        didSet {
            if showMinimap != oldValue {
                if isMinimapShown {
                    minimapView.isHidden = false
                } else {
                    minimapView.collapseOverlay()
                }
                setNeedsLayout()
            }
        }
    }
    /// Whether the minimap is on screen: ``showMinimap`` and a non-empty document. An empty
    /// document has nothing to overview, so the minimap takes no room until text arrives (every
    /// edit relayouts, which brings it back).
    var isMinimapShown: Bool {
        showMinimap && documentLength > 0
    }
    /// Whether floating overlay scrollers are shown when the content overflows. On by default.
    ///
    /// The vertical scroller is suppressed while ``showMinimap`` is true, since the minimap's
    /// viewport indicator already fills that role; the horizontal scroller is unaffected by the
    /// minimap. Both fade out when idle, or stay visible if the system's "Show scroll bars" setting
    /// is "Always".
    public var showsScrollers = true {
        didSet {
            if showsScrollers != oldValue {
                setNeedsLayout()
            }
        }
    }
    /// Hover the vertical scrollbar, or the minimap outside its viewport indicator, to preview
    /// code that is off screen. Click the strip while the popup is open to jump to the popup's
    /// first line. On by default.
    public var showsEditorFragmentPreview = true {
        didSet {
            if !showsEditorFragmentPreview {
                editorFragmentPreview.dismiss()
            }
        }
    }
    /// Width, in points, of the minimap shown when ``showMinimap`` is true.
    public var minimapWidth: CGFloat = 100 {
        didSet {
            if minimapWidth != oldValue && showMinimap {
                setNeedsLayout()
            }
        }
    }
    /// Metal is the only text renderer.
    public var isMetalRenderingActive: Bool {
        textInputView.isMetalRenderingActive
    }
    /// Called when Metal fails (no device or pipeline failure).
    public var onMetalRenderingFailure: ((String) -> Void)? {
        get { textInputView.onMetalRenderingFailure }
        set { textInputView.onMetalRenderingFailure = newValue }
    }
    /// `LineManager` handle-table counters. Benchmarks only (`@_spi(Benchmarks) import Penumbra`).
    @_spi(Benchmarks)
    public var lineHandleStatistics: LineHandleStatistics {
        let lineManager = textInputView.lineManager
        return LineHandleStatistics(
            lineCount: lineManager.lineCount,
            liveHandles: lineManager.handleCount,
            handlesCreated: lineManager.handlesCreated,
            shiftVisits: lineManager.handleShiftVisits
        )
    }
    /// Zeroes `lineHandleStatistics.handlesCreated` and `.shiftVisits`. Benchmarks only.
    @_spi(Benchmarks)
    public func resetLineHandleCounters() {
        textInputView.lineManager.resetHandleCounters()
    }
    /// Resident coverage (R8) glyph-atlas bytes for the process-wide atlas. Debug/PerfHarness only.
    public var metalGlyphAtlasBytes: Int { textInputView.metalDebugStats?.coverageAtlasBytes ?? 0 }
    /// Resident color (BGRA) glyph-atlas bytes for the process-wide atlas. Debug/PerfHarness only.
    public var metalColorAtlasBytes: Int { textInputView.metalDebugStats?.colorAtlasBytes ?? 0 }
    /// Number of line fragments this instance is currently painting via Metal. Debug/PerfHarness only.
    public var metalFragmentCount: Int { textInputView.metalDebugStats?.fragmentCount ?? 0 }
    /// Glyph + solid instance count from the last Metal encode. Debug/PerfHarness only.
    public var metalInstanceCount: Int {
        (textInputView.metalDebugStats?.glyphInstanceCount ?? 0) + (textInputView.metalDebugStats?.solidInstanceCount ?? 0)
    }
    /// Windowed p95 of `MetalRenderer.encode`, in nanoseconds. Debug/PerfHarness only.
    public var metalDrawNanosP95: Double { textInputView.metalDebugStats?.drawNanosP95 ?? 0 }
    /// Monotonic counter bumped on each successful Metal present commit. Debug/test only.
    public var metalPaintGeneration: UInt64 { textInputView.metalPaintGeneration }
    /// One non-blocking snapshot for benchmark/HUD callers that need several Metal counters.
    public var metalPerformanceStats: MetalPerformanceStats? {
        guard let stats = textInputView.metalDebugStats else {
            return nil
        }
        return MetalPerformanceStats(
            fragmentCount: stats.fragmentCount,
            glyphInstanceCount: stats.glyphInstanceCount,
            solidInstanceCount: stats.solidInstanceCount,
            coverageAtlasBytes: stats.coverageAtlasBytes,
            colorAtlasBytes: stats.colorAtlasBytes,
            drawNanosP95: stats.drawNanosP95,
            rasterCapSkipCount: stats.rasterCapSkipCount,
            instanceRebuildNanos: stats.instanceRebuildNanos,
            decorationBuildCount: stats.decorationBuildCount,
            glyphBufferRebuildCount: stats.glyphBufferRebuildCount,
            solidBufferRebuildCount: stats.solidBufferRebuildCount,
            dirtyGlyphRebuildCount: stats.dirtyGlyphRebuildCount,
            glyphExtractCount: stats.glyphExtractCount
        )
    }
    /// Glyph instance colors Metal currently holds for the line at `location` (or every fragment
    /// when `location` is `nil`), empty when Metal is inactive. Debug/test only — lets a test
    /// assert directly that a line's on-screen colors are not `theme.textColor` instead of
    /// inferring it from painted-pixel counts.
    public func metalDebugGlyphColors(atLocation location: Int? = nil) -> [SIMD4<Float>] {
        textInputView.metalDebugGlyphColors(atLocation: location)
    }
    /// Glyph instance origins Metal currently holds for the line at `location`. Debug/test only.
    public func metalDebugGlyphOrigins(atLocation location: Int? = nil) -> [SIMD2<Float>] {
        textInputView.metalDebugGlyphOrigins(atLocation: location)
    }
    /// When `true`, the Metal canvas is created with `framebufferOnly = false` so
    /// the present command buffer can read back the submitted drawable. Off in the shipping path;
    /// set it (before creating a `TextView`) only from PerfHarness / snapshot tests.
    public static var allowsMetalDrawableCapture: Bool {
        get { MetalContext.shared.allowsDrawableCapture }
        set { MetalContext.shared.allowsDrawableCapture = newValue }
    }
    /// Offscreen render of the opaque Metal glyph canvas (chrome + glyphs + decorations) at
    /// the backing scale, or `nil` when Metal is not active. Snapshot tests / PerfHarness only.
    public func captureMetalGlyphSnapshot() -> NSBitmapImageRep? {
        textInputView.captureMetalSnapshot()
    }
    /// Presented Metal canvas via drawable readback. Requires ``allowsMetalDrawableCapture`` to
    /// have been set before this view was created. Snapshot tests / PerfHarness only.
    public func captureMetalPresentedLayer() -> NSBitmapImageRep? {
        textInputView.captureMetalPresentedLayer()
    }
    /// Swift `GlyphInstance` stride used as the vertex-buffer stride. Snapshot tests / PerfHarness.
    public var metalGlyphInstanceStride: Int { textInputView.metalDebugStats?.glyphInstanceStride ?? 0 }
    /// Swift `GlyphInstance` size (may be less than stride due to alignment padding).
    public var metalGlyphInstanceSize: Int { textInputView.metalDebugStats?.glyphInstanceSize ?? 0 }
    /// Explicitly performs the expensive GPU readback used by atlas diagnostics.
    /// Returns non-zero texels, total texels, and coverage-page count.
    public func metalAtlasCensus() -> (nonzero: Int, total: Int, pages: Int)? {
        textInputView.metalAtlasCensus
    }
    /// Coordinates pluggable syntax-highlight providers (tree-sitter overlays, semantic tokens, etc.).
    public private(set) var highlightProviderCoordinator: HighlightProviderCoordinator?

    /// Attach highlight providers and begin coordinating invalidation and queries.
    public func configureHighlightProviders(_ providers: [HighlightProviding]) {
        let coordinator = HighlightProviderCoordinator()
        coordinator.attach(to: self, providers: providers)
        coordinator.onHighlightsChanged = { [weak self] in
            self?.textInputView.setNeedsDisplay()
        }
        highlightProviderCoordinator = coordinator
    }

    /// Replaces the host-supplied highlights painted over the tree-sitter colours (Java semantic
    /// tokens, for example). `range` is in UTF-16 offsets and `highlightName` is resolved by the
    /// theme like a tree-sitter capture name; a name the theme has no colour for is ignored. The
    /// highlights follow edits until the next call, dropping any that an edit overlaps.
    public func setSemanticHighlights(_ highlights: [SyntaxHighlightRange]) {
        let affectedUTF16Ranges = textInputView.semanticHighlights.lineRanges(affectedByReplacing: highlights)
        textInputView.semanticHighlights.set(highlights)
        if affectedUTF16Ranges.isEmpty {
            return
        }
        textInputView.refreshSyntaxColors(forUTF16Ranges: affectedUTF16Ranges)
    }

    /// Tree-sitter highlight captures intersecting `range`, or `[]` when there is no tree.
    func syntaxHighlightCaptures(in range: NSRange) -> [TreeSitterCapture] {
        textInputView.minimapCaptures(inByteRange: ByteRange(utf16Range: range))
    }

    private let textInputView: TextInputView
    /// For tests that check the editor is released.
    var textInputViewForTesting: AnyObject { textInputView }
    private let writeLock = DocumentWriteLock()
    private let minimapView = MinimapView(frame: .zero)
    #if DEBUG
    /// Test hook — the minimap overlay, so tests can render and probe it directly.
    var minimapViewForTesting: MinimapView { minimapView }
    /// Test hook — the gutter container, so tests can tell editor chrome apart from host chrome.
    var gutterContainerViewForTesting: EditorView { textInputView.gutterContainerView }
    /// Test hook — the overlay scrollers, so tests can probe and drive them directly.
    var scrollerOverlayForTesting: ScrollerOverlayController { scrollerOverlay }
    /// Test hook — the error stripe, so tests can read its ticks.
    var errorStripeViewForTesting: ErrorStripeView { errorStripeController.view }
    /// Test hook — how many `LineController`s are currently kept.
    var lineControllerCountForTesting: Int { textInputView.lineControllerCount }
    /// Test hook — the line index, so tests can read heights of lines not yet laid out.
    var lineManagerForTesting: LineManager { textInputView.lineManager }
    /// Test hook — the selection highlight rects the overlay currently draws.
    var selectionRectsForTesting: [TextSelectionRect] { textInputView.selectionRectsForTesting }

    var selectionHostGeometryForTesting: (frame: CGRect, bounds: CGRect) { textInputView.selectionHostGeometryForTesting }

    var totalGutterWidthForTesting: CGFloat { textInputView.totalGutterWidth }

    var stickyLineNumberColumnForTesting: (x: CGFloat, width: CGFloat)? { textInputView.stickyLineNumberColumn }
    /// Test hook — fold regions (line ranges) and method separator rows the editor currently has.
    var foldLineRangesForTesting: [ClosedRange<Int>] { textInputView.foldLineRangesForTesting }
    var methodSeparatorRowsForTesting: [Int] { textInputView.methodSeparatorRowsForTesting }
    var lineBackgroundFillsForTesting: [LineBackgroundFill] { textInputView.lineBackgroundFillsForTesting }
    var collapsedFoldLineRangesForTesting: [ClosedRange<Int>] { textInputView.collapsedFoldLineRangesForTesting }
    func updateFoldsForTesting() async { await textInputView.updateFoldsForTesting() }
    /// Test hook — the height the text itself needs (folded lines count as zero), before overscroll.
    var textContentHeightForTesting: CGFloat { textInputView.contentSize.height }

    func foldPreviewContentForTesting(headerRow row: Int, maximumLines: Int = 20) -> FoldPreviewContent? {
        textInputView.foldPreviewContentForTesting(headerRow: row, maximumLines: maximumLines)
    }
    /// Test hook — rows of the lines laid out for the current viewport, ascending.
    var visibleRowsForTesting: [Int] { textInputView.visibleRowsForTesting }
    /// Test hook — the attributed string and height a line is currently displayed with.
    func displayedLineForTesting(row: Int) -> (string: NSAttributedString, height: CGFloat)? {
        textInputView.displayedLineForTesting(row: row)
    }
    /// Test hook — the scrollbar code preview.
    var editorFragmentPreviewForTesting: EditorFragmentPreviewController { editorFragmentPreview }
    func editorFragmentPreviewContentForTesting(anchorRow: Int) -> EditorFragmentPreviewContent? {
        let window = editorFragmentRowWindow(anchorRow: anchorRow)
        return textInputView.editorFragmentPreviewContent(forRows: window.rows)
    }
    func editorFragmentPreviewWindowForTesting(anchorRow: Int) -> EditorFragmentPreview.RowWindow {
        editorFragmentRowWindow(anchorRow: anchorRow)
    }
    #endif
    private let scrollerOverlay = ScrollerOverlayController()
    private let editorFragmentPreview = EditorFragmentPreviewController()
    private let errorStripeController = ErrorStripeController()
    private let tapGestureRecognizer = EditorQuickTapGestureRecognizer()
    private var delegateAllowsEditingToBegin: Bool {
        guard isEditable else {
            return false
        }
        if let editorDelegate = editorDelegate {
            return editorDelegate.textViewShouldBeginEditing(self)
        } else {
            return true
        }
    }
    private var shouldEndEditing: Bool {
        if let editorDelegate = editorDelegate {
            return editorDelegate.textViewShouldEndEditing(self)
        } else {
            return true
        }
    }
    private var hasPendingContentSizeUpdate = false
    private var deferredInputLayoutFlushScheduled = false
    private var lastLaidOutSize: CGSize = .zero
    private var configuredTextContainerInset: NSEdgeInsets = .zero
    private let highlightNavigationController = HighlightNavigationController()
    private let distractionFreeController = DistractionFreeController()
    private var distractionFreeTrackingArea: NSTrackingArea?
    /// The find panel is built on first use: its bar (search field, replace field, segmented
    /// control) cost about 80 ms per text view at launch, and most never open it. Code that only
    /// reads or lays out the panel goes through `createdFindPanelController`, which does not build it.
    private var findPanelControllerStorage: FindPanelController?
    private var createdFindPanelController: FindPanelController? { findPanelControllerStorage }
    private var findPanelController: FindPanelController {
        if let findPanelControllerStorage { return findPanelControllerStorage }
        let controller = FindPanelController(target: self)
        controller.emphasisManager = textInputView.emphasisManager
        controller.panelView.apply(theme: theme)
        addFixedOverlaySubview(controller.panelView)
        findPanelControllerStorage = controller
        return controller
    }
    private var findPanelTopInset: CGFloat = 0

    // MARK: - Code vision

    private lazy var codeVisionController: CodeVisionController = {
        let controller = CodeVisionController(textView: self)
        addFixedOverlaySubview(controller.view)
        controller.handler = { [weak self] entry, offset in
            self?.codeVisionHandler?(entry, offset)
        }
        return controller
    }()

    /// Labels shown in a line above declarations (`3 usages`), pushing the declaration down. A lens
    /// with no entries reserves the room, so the text does not move when its numbers arrive.
    ///
    /// Lenses are display-only: not part of ``text``, never selected, copied or undone. Each is
    /// above the line holding its `utf16Offset`. Edits that move lines move the lenses with them,
    /// and replacing the whole document (``setState(_:addUndoAction:)``) clears them.
    public var codeVisionLenses: [CodeVisionLens] {
        get {
            textInputView.codeVisionLenses
        }
        set {
            textInputView.onCodeVisionChanged = { [weak self] in
                guard let self else { return }
                self.codeVisionController.update()
                self.setNeedsLayout()
            }
            textInputView.codeVisionLenses = newValue
        }
    }

    /// Called with the clicked label and the UTF-16 offset of the declaration's name.
    public var codeVisionHandler: ((_ entry: CodeVisionEntry, _ declarationOffset: Int) -> Void)?

    /// The rows whose lens is on screen, for tests.
    var codeVisionShownRowsForTesting: [Int] { codeVisionController.shownRows }

    var codeVisionViewForTesting: CodeVisionView { codeVisionController.view }

    // MARK: - Sticky lines

    private lazy var stickyLinesController: StickyLinesController = {
        let controller = StickyLinesController(textView: self)
        addFixedOverlaySubview(controller.view)
        controller.contextMenuProvider = { [weak self] in self?.makeStickyLinesMenu() }
        return controller
    }()

    /// Pins the headers of the blocks around the first visible line — class, method, `if`, loop —
    /// to the top of the editor while their bodies scroll by. Click one to jump to it. Needs a
    /// syntax tree. Off by default.
    public var showsStickyLines = false {
        didSet {
            if showsStickyLines != oldValue {
                stickyLinesController.isEnabled = showsStickyLines
                setNeedsLayout()
            }
        }
    }

    /// The most lines sticky lines may pin at once (1...10). The innermost blocks win when more enclose the top.
    public var maximumStickyLineCount: Int {
        get { stickyLinesController.maximumLineCount }
        set { stickyLinesController.maximumLineCount = newValue }
    }

    /// Called for "Configure Sticky Lines…" in the context menu of a pinned line.
    public var stickyLinesConfigureHandler: (() -> Void)?

    /// Called for "Disable Sticky Lines" (`languageOnly == false`) and "Disable for <language>" in the
    /// context menu of a pinned line. The host stores the choice and sets ``showsStickyLines``.
    public var stickyLinesDisableHandler: ((_ languageOnly: Bool) -> Void)?

    var stickyLinesInput: TextInputView { textInputView }

    var inlayHintAppearanceForTesting: InlayHintAppearance { textInputView.inlayHintAppearanceForTesting }
    var layoutManagerForTesting: LayoutManager { textInputView.layoutManagerForTesting }

    /// The inlay hint whose chip is under a window location (a mouse event's `locationInWindow`), if any.
    func inlayHint(atWindowLocation location: NSPoint) -> InlayHint? {
        textInputView.inlayHint(at: textInputView.convert(location, from: nil))
    }

    /// Called for a ⌘-click on a linked part of an inlay hint's label; return true to take the click.
    var inlayHintPartClickHandler: ((InlayHint, InlayHintLabelPart) -> Bool)? {
        get { textInputView.inlayHintPartClickHandler }
        set { textInputView.inlayHintPartClickHandler = newValue }
    }

    /// The label part under `point` (in the coordinates of ``caretRectInViewport(at:)``), for tests and hover.
    func inlayHintPart(at point: CGPoint) -> (hint: InlayHint, part: InlayHintLabelPart)? {
        textInputView.inlayHintPart(at: point)
    }

    /// The linked label part drawn underlined (anchor of its chip, range in the label), or nil.
    var hoveredInlayPart: (anchor: Int, range: NSRange)? {
        get { textInputView.hoveredInlayPart }
        set { textInputView.hoveredInlayPart = newValue }
    }

    /// The label part under a window location (a mouse event's `locationInWindow`), with its chip's anchor.
    func inlayHintPart(atWindowLocation location: NSPoint) -> (anchor: Int, hint: InlayHint, part: InlayHintLabelPart)? {
        guard let hit = textInputView.inlayHintPart(at: textInputView.convert(location, from: nil)) else { return nil }
        return (hit.hint.utf16Offset, hit.hint, hit.part)
    }

    /// Whether `location` is the start of an empty line (see ``TextInputView/isEmptyLine(atLocation:)``).
    func isEmptyLine(atLocation location: Int) -> Bool { textInputView.isEmptyLine(atLocation: location) }

    /// Where the pinned lines go: under the find bar, left of the minimap.
    var stickyLinesAvailableFrame: CGRect {
        let top = adjustedContentInset.top
        let reservedMinimapWidth = isMinimapShown ? minimapWidth : 0
        return CGRect(x: 0, y: top, width: max(bounds.width - reservedMinimapWidth, 0), height: max(bounds.height - top, 0))
    }

    /// The scopes currently pinned, outermost first, as 0-based header rows.
    var stickyLineHeaderRowsForTesting: [Int] {
        stickyLinesController.shownScopes.map(\.headerRow)
    }

    var stickyLinesViewForTesting: StickyLinesView { stickyLinesController.view }

    /// How many sticky lines are pinned right now (PerfHarness checks that the overlay is really on).
    @_spi(Benchmarks) public var stickyLineCountForBenchmarks: Int {
        stickyLinesController.shownScopes.count
    }

    func clickStickyLineForTesting(slot: Int) {
        stickyLinesController.select(slot: slot)
    }

    private func makeStickyLinesMenu() -> NSMenu? {
        guard stickyLinesConfigureHandler != nil || stickyLinesDisableHandler != nil else {
            return nil
        }
        let menu = NSMenu()
        if stickyLinesConfigureHandler != nil {
            let item = NSMenuItem(title: "Configure Sticky Lines…", action: #selector(stickyLinesConfigureAction(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if stickyLinesDisableHandler != nil {
            menu.addItem(.separator())
            let all = NSMenuItem(title: "Disable Sticky Lines", action: #selector(stickyLinesDisableAction(_:)), keyEquivalent: "")
            all.target = self
            menu.addItem(all)
            if let languageIdentifier {
                let language = NSMenuItem(title: "Disable for \(languageIdentifier.capitalized)",
                                          action: #selector(stickyLinesDisableLanguageAction(_:)), keyEquivalent: "")
                language.target = self
                menu.addItem(language)
            }
        }
        return menu
    }

    @objc private func stickyLinesConfigureAction(_ sender: Any?) {
        stickyLinesConfigureHandler?()
    }

    @objc private func stickyLinesDisableAction(_ sender: Any?) {
        stickyLinesDisableHandler?(false)
    }

    @objc private func stickyLinesDisableLanguageAction(_ sender: Any?) {
        stickyLinesDisableHandler?(true)
    }
    /// A ``scrollRangeToCenter(_:)`` request made before the view had a height.
    private var pendingCenteredRange: NSRange?
    private var preferredContentSize: CGSize {
        let horizontalOverscrollLength = max(frame.width * horizontalOverscrollFactor, 0)
        var verticalOverscrollLength = max(frame.height * verticalOverscrollFactor, 0)
        if isTypewriterScrollingEnabled {
            let viewportHeight = max(frame.height - adjustedContentInset.top - adjustedContentInset.bottom, 0)
            let typewriterOverscrollLength = TypewriterScrollingPolicy.requiredBottomOverscroll(
                viewportHeight: viewportHeight,
                anchorFraction: typewriterAnchorFraction
            )
            verticalOverscrollLength = max(verticalOverscrollLength, typewriterOverscrollLength)
        }
        verticalOverscrollLength = max(verticalOverscrollLength, bottomScrollPadding, 0)
        let baseContentSize = textInputView.contentSize
        let width = isLineWrappingEnabled ? baseContentSize.width : baseContentSize.width + horizontalOverscrollLength
        let height = baseContentSize.height + verticalOverscrollLength
        return CGSize(width: width, height: height)
    }
    private var isTypewriterScrollingSuspendedByUser = false
    private var lastTypewriterCaretMoveTime: TimeInterval = 0


    /// Create a new text view.
    /// - Parameter frame: The frame rectangle of the text view.
    override public init(frame: CGRect) {
        textInputView = TextInputView(theme: DefaultTheme())
        super.init(frame: frame)
        // Follow system text background so dark mode doesn't leave a white
        // canvas beside a dark gutter (DefaultTheme reads appearance colors).
        backgroundColor = .textBackgroundColor
        textInputView.delegate = self
        textInputView.planMultiCaretInsertion = { [unowned self] text, ranges in
            self.planMultiCaretPairs(text, in: ranges)
        }
        textInputView.onFlagsChanged = { [weak self] event in
            self?.onHoverEvent?(event)
        }
        textInputView.onTypingEvent = { [weak self] event in
            guard let self else { return }
            for observer in self.typingObservers {
                observer(event)
            }
        }
        textInputView.gutterParentView = self
        textInputView.languageConfiguration = resolvedLanguageConfiguration
        addSubview(textInputView)
        minimapView.lineDataSource = textInputView
        minimapView.scrollView = self
        minimapView.onUserScroll = { [weak self] in
            self?.suspendTypewriterScrollingForUserInteraction()
        }
        minimapView.isHidden = true
        minimapView.applyTheme()
        minimapView.collapseOverlay()
        addFixedOverlaySubview(minimapView)
        textInputView.onFoldsChanged = { [weak self] in
            self?.foldObservers.forEach { $0() }
        }
        textInputView.onStickyLinesInvalidated = { [weak self] in
            guard let self, self.showsStickyLines else { return }
            self.stickyLinesController.invalidate()
        }
        errorStripeController.fractionForOffset = { [weak self] offset in
            guard let self else { return nil }
            let input = self.textInputView
            guard offset >= 0, let row = input.lineManager.row(containingCharacterAt: min(offset, input.documentLength)) else {
                return nil
            }
            let total = input.contentSize.height
            return total > 0 ? (input.textContainerInset.top + input.lineManager.yPosition(ofRow: row)) / total : 0
        }
        // The stripe reads the shifted markers, never its own copy: edits move the ticks.
        errorStripeController.diagnosticsSource = { [weak self] in self?.textInputView.diagnostics ?? [] }
        addFixedOverlaySubview(errorStripeController.view)
        scrollerOverlay.install(in: self, themeSource: textInputView) { [weak self] in
            self?.suspendTypewriterScrollingForUserInteraction()
        }
        editorFragmentPreview.textView = self
        // Keep the minimap's indicator and the scrollers in sync with programmatic and animated
        // scrolls, which don't necessarily trigger a layout pass (see `scrollWheel`'s note).
        onDidScroll = { [weak self] in
            guard let self else { return }
            self.editorFragmentPreview.dismiss()
            if self.isMinimapShown {
                self.minimapView.setNeedsDisplayForContentChange()
            }
            self.scrollerOverlay.handleScroll()
            if self.textInputView.codeVisionStore.isEmpty == false {
                self.codeVisionController.update()
            }
            if self.showsStickyLines {
                self.stickyLinesController.update()
            }
            for observer in self.scrollObservers {
                observer()
            }
        }
        tapGestureRecognizer.addTarget(self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tapGestureRecognizer)
        installNonEditableInteraction()
        highlightNavigationController.delegate = self
        distractionFreeController.onVisibilityChange = { [weak self] isVisible, duration in
            self?.applyDistractionFreeChromeVisibility(isVisible, duration: duration)
        }
    }

    /// The initializer has not been implemented.
    /// - Parameter coder: Not used.
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Lays out subviews.
    override open func gestureRecognizerShouldBegin(_ gestureRecognizer: EditorGestureRecognizer) -> Bool {
        if gestureRecognizer === tapGestureRecognizer {
            return !isEditing && !isDragging && !isDecelerating && delegateAllowsEditingToBegin
        } else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
    }

    override open func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        textInputView.handleBackingPropertiesChange()
    }

    /// Adds the space reserved for the top-anchored find bar (``findPanelTopInset``) on top of
    /// whatever inset the host configured, so scrolling-to-top rests below the bar instead of
    /// under it. Every consumer of `adjustedContentInset` — `scrollViewport(at:)`,
    /// `minimumContentOffset`/`maximumContentOffset`, typewriter scrolling — picks this up for
    /// free.
    override open var adjustedContentInset: NSEdgeInsets {
        var inset = contentInset
        inset.top += findPanelTopInset
        return inset
    }

    override open func layoutSubviews() {
        super.layoutSubviews()
        // SwiftUI often sizes the host after the first setState. Without
        // re-arming contentSize, the document stays stuck at the zero-frame
        // measurement and scrolling dies.
        var shouldReanchorAfterLayout = false
        if frame.size != lastLaidOutSize {
            shouldReanchorAfterLayout = frame.size != .zero
            lastLaidOutSize = frame.size
            applyEffectiveTextContainerInset()
            hasPendingContentSizeUpdate = true
        }
        handleContentSizeUpdateIfNeeded()
        // Reserve room on the trailing edge for the minimap so wrapped lines stop before
        // reaching it, matching how the gutter's width is already accounted for by
        // constrainingLineWidth on the leading edge.
        let reservedMinimapWidth = isMinimapShown ? minimapWidth : 0
        // Always-visible (legacy) system scrollers take a permanent strip; overlay scrollers
        // float over the text and reserve nothing.
        let reservedScrollerWidth = scrollerOverlay.reservedTrailingWidth(for: self)
        textInputView.scrollViewWidth = frame.width - reservedMinimapWidth - reservedScrollerWidth
        textInputView.frame = CGRect(x: 0, y: 0, width: max(contentSize.width, frame.width), height: max(contentSize.height, frame.height))
        textInputView.viewport = CGRect(origin: contentOffset, size: frame.size)
        // EditorView.layout does not walk children; explicitly layout the input view
        // so viewport-driven line fragments exist for the current offset.
        textInputView.layoutIfNeeded()
        textInputView.ensureViewportSyntaxParse()
        if let canvas = subviews.compactMap({ $0 as? MetalTextCanvasView }).first,
           let clipView = subviews.first(where: { $0 is NSClipView }) {
            // Pin the canvas just above the clip view — never relative to "the first non-canvas
            // sibling", which is often the caret overlay and would hide the insertion point.
            insertFixedOverlaySubview(canvas, positioned: .above, relativeTo: clipView)
        }
        textInputView.placeSelectionChromeAboveMetalCanvas()
        bringSubviewToFront(textInputView.gutterContainerView)
        if !textInputView.codeVisionStore.isEmpty {
            codeVisionController.update()
            bringFixedOverlaySubviewToFront(codeVisionController.view)
        } else if !codeVisionController.view.isHidden {
            codeVisionController.update()
        }
        if showsStickyLines {
            stickyLinesController.update()
            bringFixedOverlaySubviewToFront(stickyLinesController.view)
        }
        if isMinimapShown {
            minimapView.isHidden = false
            minimapView.frame = CGRect(x: bounds.maxX - minimapWidth, y: 0, width: minimapWidth, height: bounds.height)
            bringSubviewToFront(minimapView)
            minimapView.setNeedsDisplayForContentChange()
        } else {
            // Collapse the overlay so the viewport-indicator's CALayer border can't sit at the
            // trailing edge. `isHidden` alone does not always clip a layer-backed child's border.
            minimapView.collapseOverlay()
        }
        if showsErrorStripe {
            let stripeView = errorStripeController.view
            stripeView.isHidden = false
            stripeView.frame = CGRect(x: bounds.maxX - ErrorStripeView.width, y: 0, width: ErrorStripeView.width, height: bounds.height)
            // Between the minimap and the scrollers; only reorder when it is not already there, so
            // a steady-state layout pass causes no view churn.
            let visibleScrollers = [scrollerOverlay.verticalScroller, scrollerOverlay.horizontalScroller].filter { !$0.isHidden }.count
            if subviews.dropLast(visibleScrollers).last !== stripeView {
                bringSubviewToFront(stripeView)
            }
        } else if !errorStripeController.view.isHidden {
            errorStripeController.view.isHidden = true
        }
        scrollerOverlay.layout(in: self)
        if let findPanel = createdFindPanelController {
            let panelHeight = findPanel.isVisible ? findPanel.panelHeight : 0
            findPanel.panelView.frame = CGRect(x: 0,
                                               y: 0,
                                               width: bounds.width - reservedMinimapWidth,
                                               height: panelHeight)
        }
        if shouldReanchorAfterLayout {
            reanchorTypewriterCaretIfNeeded()
        }
        if let pendingCenteredRange, frame.height > 0 {
            self.pendingCenteredRange = nil
            scrollRangeToCenter(pendingCenteredRange)
        }
    }

    override open func scrollWheel(with event: NSEvent) {
        if isTypewriterScrollingEnabled {
            suspendTypewriterScrollingForUserInteraction()
            cancelAnimatedScrolling()
        }
        let previousOffset = contentOffset
        isUserInitiatedScroll = true
        super.scrollWheel(with: event)
        isUserInitiatedScroll = false
        // A real offset change already refreshed the minimap and flashed the
        // scrollers in onDidScroll. Still give feedback at the document edge.
        if contentOffset == previousOffset {
            scrollerOverlay.flash()
        }
    }

    override open func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let distractionFreeTrackingArea {
            removeTrackingArea(distractionFreeTrackingArea)
        }
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        distractionFreeTrackingArea = trackingArea
    }

    /// Mouse movement and modifier-flag changes while the pointer is over the editor. Cmd-hover
    /// navigation underlines a symbol from here; the flag changes arrive via the text input,
    /// which is the first responder.
    public var onHoverEvent: ((NSEvent) -> Void)?

    private var mouseMovedObservers: [(NSEvent) -> Void] = []

    /// Calls `observer` for every mouse movement over the editor, next to ``onHoverEvent`` (which
    /// has a single owner). Observers live as long as the text view.
    public func addMouseMovedObserver(_ observer: @escaping (NSEvent) -> Void) {
        mouseMovedObservers.append(observer)
    }

    override open func mouseMoved(with event: NSEvent) {
        distractionFreeController.mouseDidMove()
        let point = convert(event.locationInWindow, from: nil)
        scrollerOverlay.mouseMoved(to: point)
        updateEditorFragmentPreview(with: event)
        // The fold hit test works in the text input's (document) coordinates, not the scroll view's.
        textInputView.updateFoldPreview(at: textInputView.convert(event.locationInWindow, from: nil))
        onHoverEvent?(event)
        for observer in mouseMovedObservers {
            observer(event)
        }
        super.mouseMoved(with: event)
    }

    /// Closes the fold and code previews that a resting pointer opened. For a host that covers the
    /// editor without the pointer leaving it.
    public func dismissHoverPreviews() {
        textInputView.dismissFoldPreview()
        dismissEditorFragmentPreview()
    }

    override open func mouseExited(with event: NSEvent) {
        dismissHoverPreviews()
        super.mouseExited(with: event)
    }

    /// Clicks land on the text input, which sits above this scroll view. A gesture recognizer
    /// added only to the scroll view does not see them.
    func addTextInputGestureRecognizer(_ recognizer: NSGestureRecognizer) {
        textInputView.addGestureRecognizer(recognizer)
    }

    /// Called when the safe area of the view changes.
    override open func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        textInputView.scrollViewSafeAreaInsets = safeAreaInsets
        hasPendingContentSizeUpdate = true
        setNeedsLayout()
    }

    /// Asks UIKit to make this object the first responder in its window.
    @discardableResult
    override open func becomeFirstResponder() -> Bool {
        if !isEditing && delegateAllowsEditingToBegin {
            _ = textInputView.resignFirstResponder()
            _ = textInputView.becomeFirstResponder()
            return true
        } else {
            return false
        }
    }

    /// Notifies this object that it has been asked to relinquish its status as first responder in its window.
    @discardableResult
    override open func resignFirstResponder() -> Bool {
        guard isEditing else {
            // Not editing, so there is no session to protect. Refusing would pin the window's
            // focus on this view and keep ``focusTextInput()`` from ever moving it to the editor.
            return true
        }
        return shouldEndEditing && textInputView.resignFirstResponder()
    }

    /// Installs the underlying text input as the window's first responder.
    ///
    /// `becomeFirstResponder()` alone does not install first-responder status in AppKit —
    /// only `NSWindow.makeFirstResponder(_:)` does, and this is the only way to reach the
    /// private `textInputView` that arrow-key navigation and selection live on. Unlike
    /// `becomeFirstResponder()`, this works for a non-editable, selectable text view too,
    /// so read-only editors can be given keyboard focus for navigation/selection/copy.
    @discardableResult
    public func focusTextInput() -> Bool {
        guard let window, isSelectable else {
            return false
        }
        return window.makeFirstResponder(textInputView)
    }

    /// Calls ``focusTextInput()``, retrying once on the next runloop turn if it fails because the
    /// view isn't attached to a window yet — e.g. when called while a SwiftUI-hosted `TextView` is
    /// still being created. Bounded to a single retry so a view that's never added to a window
    /// gives up silently rather than looping.
    public func focusTextInputWhenReady(retriesRemaining: Int = 1) {
        guard !focusTextInput() else {
            return
        }
        guard retriesRemaining > 0 else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.focusTextInputWhenReady(retriesRemaining: retriesRemaining - 1)
        }
    }

    /// Updates the custom input and accessory views when the object is the first responder.
    override open func reloadInputViews() {
        textInputView.reloadInputViews()
    }

    /// Sets the current _state_ of the editor. The state contains the text to be displayed by the editor and
    /// various additional information about the text that the editor needs to show the text.
    ///
    /// It is safe to create an instance of <code>TextViewState</code> in the background, and as such it can be
    /// created before presenting the editor to the user, e.g. when opening the document from an instance of
    /// <code>UIDocumentBrowserViewController</code>.
    ///
    /// This is the preferred way to initially set the text, language and theme on the <code>TextView</code>.
    /// - Parameter state: The new state to be used by the editor.
    /// - Parameter addUndoAction: Whether the state change can be undone. Defaults to false.
    public func setState(_ state: TextViewState, addUndoAction: Bool = false) {
        textInputView.setState(state, addUndoAction: addUndoAction)
        hasPendingContentSizeUpdate = true
        setNeedsLayout()
    }

    /// Snapshots the live buffer, line index, and language mode without copying document text.
    ///
    /// The returned state aliases the objects currently installed on this view. After a subsequent
    /// ``setState(_:addUndoAction:)``, those objects are no longer used here and the snapshot is
    /// their unique owner — safe to re-apply to restore this document (tab switch, split-pane
    /// handoff) without going through empty ``WorkbenchDocument/text`` on a file-backed buffer.
    public func makeCapturedState() -> TextViewState {
        textInputView.makeCapturedState()
    }

    /// Whether the current language mode has finished its initial syntax parse.
    ///
    /// Always `true` for plain text and for ``SyntaxParsePolicy/eager`` state after `setState`.
    /// Becomes `true` for ``SyntaxParsePolicy/deferred`` and ``SyntaxParsePolicy/viewport`` state after
    /// ``TextViewDelegate/textViewDidFinishSyntaxParse(_:)``.
    public var isSyntaxTreeReady: Bool {
        textInputView.isSyntaxTreeReady
    }

    /// Cancels an in-flight deferred syntax parse started by ``setState(_:addUndoAction:)``
    /// or ``setLanguageMode(_:completion:)``.
    ///
    /// ``TextViewDelegate/textViewDidFinishSyntaxParse(_:)`` is not called for the cancelled parse.
    public func cancelSyntaxParse() {
        textInputView.cancelSyntaxParse()
    }

    /// Returns the row and column at the specified location in the text.
    /// Common usages of this includes showing the line and column that the caret is currently located at.
    /// - Parameter location: The location is relative to the first index in the string.
    /// - Returns: The text location if the input location could be found in the string, otherwise nil.
    public func textLocation(at location: Int) -> TextLocation? {
        if let linePosition = textInputView.linePosition(at: location) {
            return TextLocation(linePosition)
        } else {
            return nil
        }
    }

    /// The row and column at `location` with only CR, LF and CRLF ending a line, as the Language
    /// Server Protocol and `EditorIntelligence` count lines. ``textLocation(at:)`` also ends lines
    /// at U+0085, U+2028 and U+2029, as the editor draws them.
    public func lspTextLocation(at location: Int) -> TextLocation? {
        textInputView.lineManager.lspLinePosition(at: location).map(TextLocation.init)
    }

    /// The location of a row and column counted as ``lspTextLocation(at:)`` counts them, or `nil`
    /// when it is outside the text.
    public func location(atLSP textLocation: TextLocation) -> Int? {
        textInputView.lineManager.location(lspLine: textLocation.lineNumber, column: textLocation.column)
    }

    /// UTF-16 offset closest to `point` in the text view's coordinate space.
    public func characterIndex(at point: CGPoint) -> Int? {
        textInputView.characterIndex(at: textInputView.convert(point, from: self))
    }

    /// Uses row geometry without typesetting the overscan lines for a semantic request.
    func inlayRequestRange(overscan: CGFloat) -> ClosedRange<Int>? {
        let manager = textInputView.lineManager
        guard manager.lineCount > 0 else { return nil }
        let first = textInputView.row(atYPosition: contentOffset.y - overscan)
        let last = textInputView.row(atYPosition: contentOffset.y + bounds.height + overscan)
        let endLine = manager.lineInfo(atRow: max(first, last))
        return manager.location(ofRow: first)...(endLine.location + endLine.length)
    }

    func isCharacterBoundary(at offset: Int) -> Bool {
        guard offset >= 0 && offset <= documentLength else { return false }
        if offset == documentLength { return true }
        return textInputView.stringView.rangeOfComposedCharacterSequence(at: offset).location == offset
    }

    // MARK: - Character and line access for key interpreters

    /// The UTF-16 unit at `offset`, or `nil` outside the text. Reads one unit without copying the
    /// document, so a key interpreter (Umbra's Vim mode) can scan the text cheaply.
    public func utf16Unit(at offset: Int) -> UInt16? {
        guard offset >= 0, offset < documentLength else { return nil }
        return textInputView.stringView.substring(in: NSRange(location: offset, length: 1))?.utf16.first
    }

    /// The row holding `offset`, clamped to the document (the end of the text is on the last row).
    public func row(containingCharacterAt offset: Int) -> Int {
        let clamped = min(max(0, offset), documentLength)
        return textInputView.lineManager.row(containingCharacterAt: clamped) ?? max(0, lineCount - 1)
    }

    /// Where `row` starts, where its text ends (before the line break) and where it ends (after the
    /// line break), or `nil` for a row outside the document.
    public func lineBounds(ofRow row: Int) -> (start: Int, contentEnd: Int, end: Int)? {
        guard row >= 0, row < textInputView.lineManager.lineCount else { return nil }
        let line = textInputView.lineManager.lineInfo(atRow: row)
        return (line.location, line.location + line.totalLength - line.delimiterLength, line.location + line.totalLength)
    }

    /// Runs `body` as exactly one undo step, however many edits it makes.
    public func performUndoStep(_ body: () -> Void) {
        textInputView.timedUndoManager.performUndoStep(body)
    }

    /// Opens one undo step that stays open across key events, so edits made over several keys
    /// (a Vim insert, from its first key to Escape) undo as one step. Undo and redo close it
    /// first; ``endUndoStep()`` closes it otherwise.
    public func beginUndoStep() {
        textInputView.timedUndoManager.beginHeldUndoStep()
    }

    /// Closes the step ``beginUndoStep()`` opened.
    public func endUndoStep() {
        textInputView.timedUndoManager.endHeldUndoStep()
    }

    /// Whether a step from ``beginUndoStep()`` is open, so a second owner can tell it would only
    /// join that step (``beginUndoStep()`` does nothing then) and must not close it.
    public var isHoldingUndoStep: Bool {
        textInputView.timedUndoManager.isHoldingUndoStep
    }

    /// Returns the character location at the specified row and column.
    /// - Parameter textLocation: The row and column in the text.
    /// - Returns: The location if the input row and column could be found in the text, otherwise nil.
    public func location(at textLocation: TextLocation) -> Int? {
        let lineIndex = textLocation.lineNumber
        guard lineIndex >= 0 && lineIndex < textInputView.lineManager.lineCount else {
            return nil
        }
        let line = textInputView.lineManager.lineInfo(atRow: lineIndex)
        guard textLocation.column >= 0 && textLocation.column <= line.totalLength else {
            return nil
        }
        return line.location + textLocation.column
    }

    /// Sets the language mode on a background thread.
    ///
    /// - Parameters:
    ///   - languageMode: The new language mode to be used by the editor.
    ///   - completion: Called when the content have been parsed or when parsing fails.
    public func setLanguageMode(_ languageMode: LanguageMode, completion: ((Bool) -> Void)? = nil) {
        textInputView.setLanguageMode(languageMode, completion: completion)
    }

    /// What VoiceOver and other assistive apps call the editor's text area (for example the file
    /// name). Nil reads as "Editor".
    public var accessibilityEditorLabel: String? {
        get { textInputView.accessibilityEditorLabel }
        set { textInputView.accessibilityEditorLabel = newValue }
    }

    /// The editor is a scroll area holding one text area, as an `NSTextView` in a scroll view is:
    /// assistive apps find the text through it.
    override open func isAccessibilityElement() -> Bool {
        true
    }

    override open func accessibilityRole() -> NSAccessibility.Role? {
        .scrollArea
    }

    override open func accessibilityLabel() -> String? {
        textInputView.accessibilityLabel()
    }

    /// The text area assistive apps read, for tests.
    var accessibilityTextArea: TextInputView { textInputView }

    override open func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        if !children.contains(where: { ($0 as AnyObject) === textInputView }) {
            children.insert(textInputView, at: 0)
        }
        return children
    }

    /// Inserts text at the location of the caret or, if no selection or caret is present, at the end of the text.
    /// - Parameter text: A string to insert.
    open func insertText(_ text: String) {
        textInputView.insertText(text)
    }

    /// Replaces the text that is in the specified range.
    /// - Parameters:
    ///   - range: A range of text in the document.
    ///   - text: A string to replace the text in range.
    public func replace(_ range: NSRange, withText text: String) {
        let indexedRange = IndexedRange(range)
        textInputView.replace(indexedRange, withText: text)
    }

    /// Applies an edit that was made in another view of the same document, so this view keeps
    /// showing the same text (a split editor on one file).
    ///
    /// Unlike ``replace(_:withText:)`` this is not the user's edit: carets and selections stay on
    /// the text they were on instead of jumping to the end of the replacement, the view does not
    /// scroll to follow the caret, and the delegate is not told (the host already knows about the
    /// edit from the view it happened in). The edit is still recorded for undo, so this view's
    /// undo history matches the document's edit order.
    /// - Returns: `false` when `range` does not fit this view's text, meaning it has drifted from
    ///   the original and the host should reload it.
    @discardableResult
    public func applyMirroredEdit(_ range: NSRange, replacementText: String) -> Bool {
        guard range.location >= 0, range.length >= 0, range.upperBound <= documentLength else {
            return false
        }
        let previousSelections = selectedRanges
        let savedDelegate = editorDelegate
        editorDelegate = nil
        isApplyingMirroredEdit = true
        defer {
            isApplyingMirroredEdit = false
            editorDelegate = savedDelegate
        }
        textInputView.replaceText(in: range, with: replacementText, updateSelection: false)
        let newLength = (replacementText as NSString).length
        let delta = newLength - range.length
        func map(_ position: Int) -> Int {
            if position <= range.location { return position }
            if position >= range.upperBound { return position + delta }
            return range.location + newLength
        }
        selectedRanges = previousSelections.map { selection in
            let start = map(selection.location)
            return NSRange(location: start, length: max(0, map(selection.upperBound) - start))
        }
        return true
    }

    /// Replaces the text in the specified matches.
    /// - Parameters:
    ///   - batchReplaceSet: Set of ranges to replace with a text.
    public func replaceText(in batchReplaceSet: BatchReplaceSet) {
        textInputView.replaceText(in: batchReplaceSet)
    }

    /// Deletes a character from the displayed text.
    public func deleteBackward() {
        textInputView.deleteBackward()
    }

    /// Returns the text in the specified range.
    /// - Parameter range: A range of text in the document.
    /// - Returns: The substring that falls within the specified range.
    public func text(in range: NSRange) -> String? {
        textInputView.text(in: range)
    }

    /// Returns the syntax node at the specified location in the document.
    ///
    /// This can be used with character pairs to determine if a pair should be inserted or not.
    /// For example, a character pair consisting of two quotes (") to surround a string, should probably not be
    /// inserted when the quote is typed while the caret is already inside a string.
    ///
    /// This requires a language to be set on the editor.
    /// - Parameter location: A location in the document.
    /// - Returns: The syntax node at the location.
    public func syntaxNode(at location: Int) -> SyntaxNode? {
        textInputView.syntaxNode(at: location)
    }

    /// Performs a keymap action programmatically — the same entry point key bindings use.
    /// Core actions run directly; anything else is offered to ``editorActionHandler``.
    /// - Returns: `true` if the action was handled.
    @discardableResult
    public func perform(_ action: EditorActionID) -> Bool {
        if textInputView.performKeymapAction(action, isEditable: isEditable) {
            return true
        }
        if editorActionHandler?(action) == true {
            return true
        }
        switch action {
        case .navigateBack:
            return navigateBack()
        case .navigateForward:
            return navigateForward()
        case .lastEditLocation:
            return goToLastEditLocation()
        case .nextChange:
            return goToChange(forward: true)
        case .previousChange:
            return goToChange(forward: false)
        case .reformatCode:
            return textInputView.performFallbackAction(action, isEditable: isEditable)
        case .toggleMethodSeparators:
            showMethodSeparators.toggle()
            return true
        case .toggleOccurrenceHighlighting:
            highlightsOccurrencesOfSelection.toggle()
            return true
        default:
            return false
        }
    }

    /// A plain language identifier (`"swift"`, `"python"`, …) for features that vary by
    /// language: ``applicableSurroundTemplates()`` and ``languageConfiguration``. Not derived
    /// automatically — set it alongside ``setLanguageMode(_:completion:)`` if you use those
    /// features. See ``LanguageIdentifier``.
    public var languageIdentifier: String? {
        didSet {
            if languageIdentifier != oldValue {
                textInputView.languageConfiguration = resolvedLanguageConfiguration
            }
        }
    }

    /// Templates offered by ``EditorActionID/surroundWith``. Defaults to
    /// ``SurroundTemplate/builtIns``.
    public var surroundTemplates: [SurroundTemplate] = SurroundTemplate.builtIns

    /// ``surroundTemplates`` filtered to those applicable to ``languageIdentifier``.
    public func applicableSurroundTemplates() -> [SurroundTemplate] {
        surroundTemplates.filter { $0.applies(to: languageIdentifier) }
    }

    /// Per-language behaviour for method separators, breadcrumbs, and occurrence highlighting,
    /// keyed on ``languageIdentifier``. Defaults to ``LanguageConfigurationRegistry/builtIns``.
    public var languageConfigurations: LanguageConfigurationRegistry = .builtIns {
        didSet {
            textInputView.languageConfiguration = resolvedLanguageConfiguration
        }
    }

    /// Set to force a specific configuration regardless of ``languageIdentifier``. `nil` (default)
    /// resolves from ``languageConfigurations``.
    public var languageConfigurationOverride: LanguageConfiguration? {
        didSet {
            textInputView.languageConfiguration = resolvedLanguageConfiguration
        }
    }

    /// The configuration currently in effect: ``languageConfigurationOverride`` if set, otherwise
    /// ``languageConfigurations`` resolved for ``languageIdentifier`` (falling back to
    /// ``LanguageConfiguration/generic``).
    public var languageConfiguration: LanguageConfiguration {
        resolvedLanguageConfiguration
    }

    private var resolvedLanguageConfiguration: LanguageConfiguration {
        languageConfigurationOverride ?? languageConfigurations.configuration(for: languageIdentifier)
    }

    /// Draw a hairline separator above each method/function (and type) declaration, IntelliJ-style.
    /// Uses ``languageConfiguration`` to decide what a declaration is. Off by default.
    /// Draws a vertical guide at each indentation level of the visible lines (one level is the indent width).
    /// Blank lines continue the guides of the block they sit in. Defaults to `false`.
    public var showsIndentGuides: Bool {
        get { textInputView.showIndentGuides }
        set { textInputView.showIndentGuides = newValue }
    }

    public var showMethodSeparators: Bool {
        get {
            textInputView.showMethodSeparators
        }
        set {
            textInputView.showMethodSeparators = newValue
        }
    }

    /// Highlight every other occurrence of the current selection (or the word under the caret when
    /// the selection is empty). Off by default.
    public var highlightsOccurrencesOfSelection: Bool {
        get {
            textInputView.highlightsOccurrencesOfSelection
        }
        set {
            textInputView.highlightsOccurrencesOfSelection = newValue
        }
    }

    /// Marks the block the caret is in with a bar along the fold ribbon (IntelliJ's "Highlight
    /// current scope"). The blocks are the fold regions, so it needs ``isLineFoldingEnabled``.
    /// Off by default.
    public var highlightsCurrentScope: Bool {
        get {
            textInputView.highlightsCurrentScope
        }
        set {
            textInputView.highlightsCurrentScope = newValue
        }
    }

    /// Wraps the current selection using `template`, expanding its snippet body with the
    /// selection substituted for `$TM_SELECTED_TEXT` and re-indenting to the current line.
    public func surroundSelection(with template: SurroundTemplate) {
        textInputView.surroundSelection(with: template)
    }

    /// Inserts an expanded snippet and starts a tab-stop session when the expansion has numbered stops.
    public func insertSnippet(_ expansion: SnippetExpansion, replacing range: NSRange, extraIndentPerNewline: Int = 0) {
        textInputView.insertSnippet(expansion, replacing: range, extraIndentPerNewline: extraIndentPerNewline)
    }

    /// True while an input method holds uncommitted (marked) text, such as a CJK composition. A host
    /// that rewrites or saves the buffer on its own waits until this is false.
    public var isComposingText: Bool {
        textInputView.hasMarkedText()
    }

    /// Ends a composition, keeping its text as typed. For an edit the user asked for at the caret, such as
    /// accepting a completion.
    func endComposition() {
        textInputView.endComposition()
    }

    /// True while Tab / Shift-Tab cycle snippet placeholders.
    public var hasActiveSnippetSession: Bool {
        textInputView.hasActiveSnippetSession
    }

    @discardableResult
    public func advanceSnippetSession() -> Bool {
        textInputView.advanceSnippetSession()
    }

    @discardableResult
    public func retreatSnippetSession() -> Bool {
        textInputView.retreatSnippetSession()
    }

    public func cancelSnippetSession() {
        textInputView.cancelSnippetSession()
    }

    /// Re-indents the lines touched by the current selection using the active language mode's
    /// indentation rules. This is the non-LSP fallback for ``EditorActionID/reformatCode``;
    /// prefer an LSP formatter when one is available.
    public func reindentSelectedLines() {
        textInputView.reindentSelectedLines()
    }

    // MARK: - Navigation history

    /// Back/forward stack of caret positions for ``EditorActionID/navigateBack`` /
    /// ``navigateForward`` (⌘[ / ⌘]). Fed automatically by significant cursor moves and by
    /// ``recordNavigationCheckpoint()`` before programmatic jumps. Assign a shared instance
    /// across several text views (e.g. a workbench's panes) to get cross-document history.
    public var navigationHistory = NavigationHistory()
    /// Identifier the host assigns to the current document, copied onto every
    /// ``NavigationEntry`` so a multi-document host can route a cross-file back/forward jump.
    public var documentIdentifier: UUID?
    /// The workbench's intelligence identity can differ from its navigation identity.
    var intelligenceDocumentID: DocumentID?
    /// URL of the current document, if any — also copied onto ``NavigationEntry`` values.
    public var documentURL: URL?
    /// Invoked when back/forward lands on an entry belonging to a *different* document. Return
    /// `true` if the host performed the navigation (opened the file and focused the location);
    /// otherwise `TextView` falls back to moving within the current document.
    public var onNavigateToHistoryEntry: ((NavigationEntry) -> Bool)?
    private var isApplyingHistoryNavigation = false

    /// The current caret position as a ``NavigationEntry``.
    public func currentNavigationEntry() -> NavigationEntry {
        let location = selectedRange.location
        let position = textLocation(at: location) ?? TextLocation(lineNumber: 0, column: 0)
        return NavigationEntry(documentID: documentIdentifier, url: documentURL, location: position)
    }

    /// Records the current caret position as a history stop — call right before any
    /// programmatic jump the user should be able to step back from.
    public func recordNavigationCheckpoint() {
        guard !isApplyingHistoryNavigation else { return }
        navigationHistory.recordCheckpoint(currentNavigationEntry())
    }

    @discardableResult
    public func navigateBack() -> Bool {
        guard let target = navigationHistory.goBack(from: currentNavigationEntry()) else { return false }
        return applyHistoryEntry(target)
    }

    @discardableResult
    public func navigateForward() -> Bool {
        guard let target = navigationHistory.goForward(from: currentNavigationEntry()) else { return false }
        return applyHistoryEntry(target)
    }

    /// Moves the caret to where the text was last edited, and on a repeat to the edit before it.
    /// The place the caret came from becomes a back stop.
    @discardableResult
    public func goToLastEditLocation() -> Bool {
        guard let target = navigationHistory.lastEditLocation(from: currentNavigationEntry()) else { return false }
        recordNavigationCheckpoint()
        return applyHistoryEntry(target)
    }

    /// Moves the caret to the start of the next (or previous) changed line in the gutter's change
    /// stripe, wrapping at the ends. False when there are no changes.
    @discardableResult
    public func goToChange(forward: Bool) -> Bool {
        let rows = Set(gutterChanges.map { $0.firstRow }).sorted()
        guard !rows.isEmpty else { return false }
        let caretRow = textLocation(at: selectedRange.location)?.lineNumber ?? 0
        let target = forward
            ? (rows.first { $0 > caretRow } ?? rows[0])
            : (rows.last { $0 < caretRow } ?? rows[rows.count - 1])
        guard let location = location(at: TextLocation(lineNumber: target, column: 0)) else { return false }
        recordNavigationCheckpoint()
        let range = NSRange(location: location, length: 0)
        selectedRange = range
        scrollRangeToCenterIfNeeded(range)
        return true
    }

    private func applyHistoryEntry(_ entry: NavigationEntry) -> Bool {
        if entry.documentID != documentIdentifier || entry.url != documentURL,
           onNavigateToHistoryEntry?(entry) == true {
            return true
        }
        // The text may have become shorter since: the closest place that is left is better than nothing.
        let row = min(max(entry.location.lineNumber, 0), max(textInputView.lineManager.lineCount - 1, 0))
        let line = textInputView.lineManager.lineInfo(atRow: row)
        let location = line.location + min(max(entry.location.column, 0), line.length)
        isApplyingHistoryNavigation = true
        defer { isApplyingHistoryNavigation = false }
        textInputView.selection = NSRange(location: location, length: 0)
        scrollRangeToVisible(NSRange(location: location, length: 0))
        return true
    }

    /// Checks if the specified locations is within the indentation of the line.
    ///
    /// - Parameter location: A location in the document.
    /// - Returns: True if the location is within the indentation of the line, otherwise false.
    public func isIndentation(at location: Int) -> Bool {
        textInputView.isIndentation(at: location)
    }

    /// Decreases the indentation level of the selected lines.
    public func shiftLeft() {
        textInputView.shiftLeft()
    }

    /// Increases the indentation level of the selected lines.
    public func shiftRight() {
        textInputView.shiftRight()
    }

    /// Moves the selected lines up by one line.
    ///
    /// Calling this function has no effect when the selected lines include the first line in the text view.
    public func moveSelectedLinesUp() {
        textInputView.moveSelectedLinesUp()
    }

    /// Moves the selected lines down by one line.
    ///
    /// Calling this function has no effect when the selected lines include the last line in the text view.
    public func moveSelectedLinesDown() {
        textInputView.moveSelectedLinesDown()
    }

    /// Expands the selection to the full contents of every line it touches, including each line's
    /// trailing line break (⌘L). Runs per caret when multiple selections are active. Calling it
    /// again with the resulting selection has no further effect.
    public func selectLines() {
        textInputView.selectLines()
    }

    /// Inserts a copy of every line touched by the current selection immediately below it, in a
    /// single undo step, leaving the caret set on the inserted copy (⌘D).
    public func duplicateSelectedLines() {
        textInputView.duplicateSelectedLines()
    }

    /// Deletes every line touched by the current selection, in a single undo step (⌘⌫). Deleting
    /// the whole document leaves one empty line with the caret at the start.
    public func deleteSelectedLines() {
        textInputView.deleteSelectedLines()
    }

    /// Toggles the active language's line comment over every row touched by the current
    /// selection(s) (⌘/). Comments if any touched non-blank row lacks the prefix; otherwise
    /// uncomments. Multi-caret aware, one undo step. No-op when the language mode has no
    /// ``TreeSitterLanguage/lineCommentPrefix``.
    public func toggleComment() {
        textInputView.toggleComment()
    }

    /// Finishes the statement on each caret's line and starts a new line: closes open brackets and
    /// strings, then adds `;`, or ` {}` with the caret inside for a header that takes a body
    /// (`if`, `for`, a method, a class, …). Only C-style languages (those whose
    /// ``TreeSitterLanguage/enterBehavior`` sets `cStyleIndent`) get this; elsewhere it is Start
    /// New Line. One undo step. Bound to ⇧⌘↵ in the IntelliJ keymap.
    ///
    /// `preservingCaretInsideParens` appends the terminator but leaves the caret where it is, for
    /// a method completion that was just accepted inside `()`.
    public func completeStatement(preservingCaretInsideParens: Bool = false) {
        textInputView.completeStatement(preservingCaretInsideParens: preservingCaretInsideParens)
    }

    /// Wraps the selection, or the caret's line when nothing is selected, in the language's
    /// block-comment delimiters (`/* */`, `<!-- -->`), or removes them when the selection or
    /// caret is already inside such a comment. Does nothing for a language without block
    /// comments. Multi-caret aware, one undo step. Bound to ⌥⌘/ in the IntelliJ keymap.
    public func toggleBlockComment() {
        textInputView.toggleBlockComment()
    }

    /// Inserts a new, indent-matched blank line above every row touched by the current
    /// selection(s) (⌘⏎), one undo step, caret left on the new line(s).
    public func insertLineAbove() {
        textInputView.insertLine(above: true)
    }

    /// Inserts a new, indent-matched blank line below every row touched by the current
    /// selection(s) (⌘⇧⏎), one undo step, caret left on the new line(s).
    public func insertLineBelow() {
        textInputView.insertLine(above: false)
    }

    /// Sorts every contiguous block of rows touched by the current selection(s), ascending,
    /// case-sensitive, one undo step. A single-row block is left alone.
    public func sortSelectedLinesAscending() {
        textInputView.sortSelectedLines(descending: false)
    }

    /// Sorts every contiguous block of rows touched by the current selection(s), descending,
    /// case-sensitive, one undo step. A single-row block is left alone.
    public func sortSelectedLinesDescending() {
        textInputView.sortSelectedLines(descending: true)
    }

    /// Reverses the order of every contiguous block of rows touched by the selection(s), one undo step.
    /// Selects the contents of the innermost brackets or quotes around each selection; repeated, it takes the
    /// delimiters too, then the next pair out.
    public func selectInsidePair() {
        textInputView.selectInsidePair()
    }

    /// Removes the innermost brackets or quotes around the (single) selection, keeping their contents.
    public func unwrapSelection() {
        textInputView.unwrapSelection()
    }

    public func reverseSelectedLines() {
        textInputView.reverseSelectedLines()
    }

    /// Cycles selected text (or the word at each caret when the selection is empty) through
    /// lower → UPPER → Title case, one undo step (⌘⇧U). Multi-caret aware.
    public func toggleCase() {
        textInputView.toggleCase()
    }

    /// Attempts to detect the indent strategy used in the document. This may return an unknown strategy even
    /// when the document contains indentation.
    public func detectIndentStrategy() -> DetectedIndentStrategy {
        textInputView.detectIndentStrategy()
    }

    /// Go to the beginning of the line at the specified index.
    ///
    /// The target line is centered vertically in the viewport, matching navigation
    /// scrolling (Go to Definition, gutter markers).
    ///
    /// - Parameter lineIndex: Index of line to navigate to.
    /// - Parameter selection: The placement of the caret on the line.
    /// - Returns: True if the text view could navigate to the specified line index, otherwise false.
    @discardableResult
    public func goToLine(_ lineIndex: Int, select selection: GoToLineSelection = .beginning) -> Bool {
        guard lineIndex >= 0 && lineIndex < textInputView.lineManager.lineCount else {
            return false
        }
        recordNavigationCheckpoint()
        // I'm not exactly sure why this is necessary but if the text view is the first responder as we jump
        // to the line and we don't resign the first responder first, the caret will disappear after we have
        // jumped to the specified line.
        resignFirstResponder()
        becomeFirstResponder()
        let line = textInputView.lineManager.lineInfo(atRow: lineIndex)
        textInputView.prepareLineForDisplay(atLocation: line.location)
        layoutIfNeeded()
        switch selection {
        case .beginning:
            textInputView.selection = NSRange(location: line.location, length: 0)
        case .end:
            textInputView.selection = NSRange(location: line.location + line.length, length: 0)
        case .line:
            textInputView.selection = NSRange(location: line.location, length: line.length)
        }
        scrollRangeToCenter(textInputView.selection ?? NSRange(location: line.location, length: 0))
        return true
    }

    /// Search for the specified query.
    ///
    /// Synchronous; materializes file-backed buffers. Prefer ``FindSearchEngine`` with a
    /// piece-tree snapshot for large documents.
    ///
    /// The code below shows how a ``SearchQuery`` can be constructed and passed to ``search(for:)``.
    ///
    /// ```swift
    /// let query = SearchQuery(text: "foo", matchMethod: .contains, isCaseSensitive: false)
    /// let results = textView.search(for: query)
    /// ```
    ///
    /// - Parameter query: Query to find matches for.
    /// - Returns: Results matching the query.
    public func search(for query: SearchQuery) -> [SearchResult] {
        let searchController = SearchController(stringView: textInputView.stringView)
        searchController.delegate = self
        return searchController.search(for: query)
    }

    /// Search for the specified query and return results that take a replacement string into account.
    ///
    /// When searching for a regular expression this function will perform pattern matching and take the matched groups into account in the returned results.
    ///
    /// The code below shows how a ``SearchQuery`` can be constructed and passed to ``search(for:replacingMatchesWith:)`` and how the returned search results can be used to perform a replace operation.
    ///
    /// ```swift
    /// let query = SearchQuery(text: "foo", matchMethod: .contains, isCaseSensitive: false)
    /// let results = textView.search(for: query, replacingMatchesWith: "bar")
    /// let replacements = results.map { BatchReplaceSet.Replacement(range: $0.range, text: $0.replacementText) }
    /// let batchReplaceSet = BatchReplaceSet(replacements: replacements)
    /// textView.replaceText(in: batchReplaceSet)
    /// ```
    ///
    /// - Parameters:
    ///   - query: Query to find matches for.
    ///   - replacementString: String to replace matches with. Can refer to groups in a regular expression using $0, $1, $2 etc.
    /// - Returns: Results matching the query.
    public func search(for query: SearchQuery, replacingMatchesWith replacementString: String) -> [SearchReplaceResult] {
        let searchController = SearchController(stringView: textInputView.stringView)
        searchController.delegate = self
        return searchController.search(for: query, replacingMatchesWith: replacementString)
    }

    /// Returns a peek into the text view's underlying attributed string.
    /// - Parameter range: Range of text to include in text view. The returned result may span a larger range than the one specified.
    /// - Returns: Text preview containing the specified range.
    public func textPreview(containing range: NSRange) -> TextPreview? {
        textInputView.textPreview(containing: range)
    }

    /// Selects a highlighted range behind the selected range if possible.
    public func selectPreviousHighlightedRange() {
        highlightNavigationController.selectPreviousRange()
    }

    /// Selects a highlighted range after the selected range if possible.
    public func selectNextHighlightedRange() {
        highlightNavigationController.selectNextRange()
    }

    /// Selects the highlighed range at the specified index.
    /// - Parameter index: Index of highlighted range to select. An index outside the highlighted ranges does nothing.
    public func selectHighlightedRange(at index: Int) {
        recordNavigationCheckpoint()
        highlightNavigationController.selectRange(at: index)
    }

    /// Shows the built-in find panel.
    public func showFindPanel(mode: FindPanelMode = .find) {
        findPanelController.show(mode: mode)
        setNeedsLayout()
    }

    /// Hides the built-in find panel.
    public func hideFindPanel() {
        findPanelController.hide()
        setNeedsLayout()
    }

    /// Toggles the built-in find panel. Bound to ⌘F / ⌥⌘F when the editor is focused.
    public func toggleFindPanel(mode: FindPanelMode = .find) {
        findPanelController.toggle(mode: mode)
        setNeedsLayout()
    }

    /// Selects the next match of the last find query and scrolls to it, whether or not the find
    /// panel is showing. Opens the panel when there is no query yet. ⌘G in the IntelliJ keymap.
    public func findNext() {
        findPanelController.findNext()
        setNeedsLayout()
    }

    /// Selects the previous match of the last find query. ⇧⌘G in the IntelliJ keymap.
    public func findPrevious() {
        findPanelController.findPrevious()
        setNeedsLayout()
    }

    /// Characters drawn with a warning border even when ordinary invisible-character rendering is off.
    public var warningCharacters: Set<Character> {
        get {
            textInputView.warningCharacters
        }
        set {
            textInputView.warningCharacters = newValue
        }
    }

    /// When the page guide is shown, shades the region to the right of the guide column.
    public var showReformattingGuideShading: Bool {
        get {
            textInputView.showReformattingGuideShading
        }
        set {
            textInputView.showReformattingGuideShading = newValue
        }
    }

    /// Synchronously displays the visible lines. This can be used to immediately update the visible lines after setting the theme. Use with caution as this redisplaying the visible lines can be a costly operation.
    public func redisplayVisibleLines() {
        textInputView.redisplayVisibleLines()
    }
}

// MARK: - Scrolling
extension TextView {
    /// A Boolean value that indicates whether the text view has any text.
    public var hasText: Bool {
        textInputView.hasText
    }

    /// Scrolls the text view to reveal the text in the specified range.
    ///
    /// The function will scroll the text view as little as possible while revealing as much as possible of the specified range. It is not guaranteed that the entire range is visible after performing the scroll.
    ///
    /// - Parameters:
    ///   - range: The range of text to scroll into view.
    public func scrollRangeToVisible(_ range: NSRange) {
        // Only typeset the lines actually needed to compute the caret rects below, instead of
        // every line in the document up to range.upperBound.
        textInputView.prepareLineForDisplay(atLocation: range.lowerBound)
        if range.length > 0 {
            textInputView.prepareLineForDisplay(atLocation: range.upperBound)
        }
        justScrollRangeToVisible(range)
    }

    /// Scrolls so the line holding the start of `range` sits in the vertical center of the
    /// viewport, as navigation does (Go to Definition, gutter markers), and reveals the range
    /// horizontally. The offset is clamped, so a line near either end of the document stays
    /// where scrolling can put it. Before the view has a height the request waits for layout.
    public func scrollRangeToCenter(_ range: NSRange) {
        guard frame.height > 0 else {
            pendingCenteredRange = range
            return
        }
        pendingCenteredRange = nil
        syncContentSizeIfNeeded()
        textInputView.prepareLineForDisplay(atLocation: range.lowerBound)
        guard let offset = contentOffsetForTypewriterAnchor(at: range.lowerBound, fraction: 0.5) else {
            scrollRangeToVisible(range)
            return
        }
        adjustContentOffset(to: offset)
    }

    /// Reveals `range` the way search does: when the line holding its start is already inside
    /// the viewport, scrolls only as needed (horizontally) like ``scrollRangeToVisible(_:)``;
    /// otherwise centers it like ``scrollRangeToCenter(_:)``.
    public func scrollRangeToCenterIfNeeded(_ range: NSRange) {
        guard frame.height > 0 else {
            scrollRangeToCenter(range)
            return
        }
        syncContentSizeIfNeeded()
        textInputView.prepareLineForDisplay(atLocation: range.lowerBound)
        let caretRect = textInputView.caretRect(at: range.lowerBound)
        let viewport = scrollViewport(at: contentOffset)
        if caretRect.minY >= viewport.minY && caretRect.maxY <= viewport.maxY {
            scrollRangeToVisible(range)
        } else {
            scrollRangeToCenter(range)
        }
    }
}

private extension TextView {
    @objc private func handleTap(_ gestureRecognizer: EditorTapGestureRecognizer) {
        guard isSelectable else {
            return
        }
        if gestureRecognizer.state == .ended {
            resumeTypewriterScrollingAfterCaretRepositioning()
            let point = gestureRecognizer.location(in: textInputView)
            let oldSelectedRange = textInputView.selection
            textInputView.moveCaret(to: point)
            if textInputView.selection != oldSelectedRange {
                layoutIfNeeded()
            }
            if isEditable {
                installEditableInteraction()
                becomeFirstResponder()
            }
        }
    }

    /// Character pairs at several carets (`TextInputView.planMultiCaretInsertion`): each caret is
    /// judged on its own text, the same rules as for one caret — skip over a trailing component
    /// right after it, wrap a selection, complete a pair where `CharacterPairContext` allows — and
    /// a caret where no pair applies gets the plain character. Nil when no caret pairs.
    func planMultiCaretPairs(_ text: String, in ranges: [NSRange]) -> [TextInputView.MultiCaretInsertion]? {
        guard isEditable, textInputView.isInsertingTypedText, !textInputView.isRestoringPreviouslyDeletedText else {
            return nil
        }
        let trailingPair = characterPairs.first { $0.trailing == text }
        let leadingPair = characterPairs.first { $0.leading == text }
        guard trailingPair != nil || leadingPair != nil else {
            return nil
        }
        var plans: [TextInputView.MultiCaretInsertion] = []
        var paired = false
        for range in ranges {
            if let pair = trailingPair, range.length == 0 {
                let trailingLength = pair.trailing.utf16.count
                let following = textInputView.text(in: NSRange(location: range.location, length: trailingLength))
                if following == pair.trailing,
                   editorDelegate?.textView(self, shouldSkipTrailingComponentOf: pair, in: range) ?? true {
                    plans.append(.init(replacement: nil, selectionOffset: trailingLength, selectionLength: 0))
                    paired = true
                    continue
                }
            }
            if let pair = leadingPair, editorDelegate?.textView(self, shouldInsert: pair, in: range) ?? true {
                let leadingLength = pair.leading.utf16.count
                if range.length == 0 {
                    let completes = (pair as? BasicCharacterPair).map { shouldCompleteCharacterPair($0, at: range.location) } ?? true
                    if completes {
                        plans.append(.init(replacement: pair.leading + pair.trailing, selectionOffset: leadingLength, selectionLength: 0))
                        paired = true
                        continue
                    }
                } else if let selected = textInputView.text(in: range) {
                    plans.append(.init(replacement: pair.leading + selected + pair.trailing,
                                       selectionOffset: leadingLength, selectionLength: range.length))
                    paired = true
                    continue
                }
            }
            guard editorDelegate?.textView(self, shouldChangeTextIn: range, replacementText: text) ?? true else {
                return []
            }
            plans.append(.init(replacement: text, selectionOffset: text.utf16.count, selectionLength: 0))
        }
        return paired ? plans : nil
    }

    private func insertLeadingComponent(of characterPair: CharacterPair, in range: NSRange) -> Bool {
        let shouldInsertCharacterPair = editorDelegate?.textView(self, shouldInsert: characterPair, in: range) ?? true
        guard shouldInsertCharacterPair else {
            return false
        }
        guard let selectedRange = textInputView.selection else {
            return false
        }
        if selectedRange.length == 0 {
            if let basicPair = characterPair as? BasicCharacterPair,
               !shouldCompleteCharacterPair(basicPair, at: range.location) {
                return false
            }
            textInputView.insertText(characterPair.leading + characterPair.trailing)
            textInputView.selection = NSRange(location: range.location + characterPair.leading.count, length: 0)
            return true
        } else if let text = textInputView.text(in: selectedRange) {
            let modifiedText = characterPair.leading + text + characterPair.trailing
            let indexedRange = IndexedRange(selectedRange)
            textInputView.replace(indexedRange, withText: modifiedText)
            textInputView.selection = NSRange(location: range.location + characterPair.leading.count, length: range.length)
            return true
        } else {
            return false
        }
    }

    /// Closes the tag being typed, reading at most ``TagAutoCloser/maximumLookBehind`` units back.
    private func applyTagAutoClosing(typed: String, at location: Int) -> Bool {
        guard !isMultiCursorActive else {
            return false
        }
        let start = max(0, location - TagAutoCloser.maximumLookBehind)
        var before = textInputView.text(in: NSRange(location: start, length: location - start)) ?? ""
        if start > 0, let lineBreak = before.firstIndex(where: \.isNewline) {
            // A window that begins mid-line could begin inside a tag or comment.
            before = String(before[before.index(after: lineBreak)...])
        }
        let afterLength = min(TagAutoCloser.lookAheadLength, max(0, textInputView.stringView.length - location))
        let after = textInputView.text(in: NSRange(location: location, length: afterLength)) ?? ""
        guard let edit = TagAutoCloser.edit(typed: typed,
                                            textBefore: before,
                                            textAfter: after,
                                            options: tagAutoClosing,
                                            voidTags: voidTagNames) else {
            return false
        }
        textInputView.insertText(edit.text)
        textInputView.selection = NSRange(location: location + edit.caretOffset, length: 0)
        return true
    }

    /// Reads a bounded window around `location`, so the cost per keystroke does not depend on the
    /// document's size.
    private func shouldCompleteCharacterPair(_ pair: BasicCharacterPair, at location: Int) -> Bool {
        let length = textInputView.stringView.length
        let beforeLength = min(CharacterPairContext.lookBehindLength, location)
        let afterLength = min(CharacterPairContext.lookAheadLength, max(0, length - location))
        let before = textInputView.text(in: NSRange(location: location - beforeLength, length: beforeLength)) ?? ""
        let after = textInputView.text(in: NSRange(location: location, length: afterLength)) ?? ""
        return CharacterPairContext.shouldAutoInsert(kind: pair.kind, textBefore: before, textAfter: after)
    }

    private func skipInsertingTrailingComponent(of characterPair: CharacterPair, in range: NSRange) -> Bool {
        // When typing the trailing component of a character pair, e.g. ) or } and the cursor is just in front of that character,
        // the delegate is asked whether the text view should skip inserting that character. If the character is skipped,
        // then the caret is moved after the trailing character component.
        let followingTextRange = NSRange(location: range.location + range.length, length: characterPair.trailing.count)
        let followingText = textInputView.text(in: followingTextRange)
        guard followingText == characterPair.trailing else {
            return false
        }
        let shouldSkip = editorDelegate?.textView(self, shouldSkipTrailingComponentOf: characterPair, in: range) ?? true
        if shouldSkip {
            moveCaret(byOffset: characterPair.trailing.count)
            return true
        } else {
            return false
        }
    }

    private func moveCaret(byOffset offset: Int) {
        if let selectedRange = textInputView.selection {
            textInputView.selection = NSRange(location: selectedRange.location + offset, length: 0)
        }
    }

    private func handleContentSizeUpdateIfNeeded() {
        if hasPendingContentSizeUpdate {
            // We don't want to update the content size when the scroll view is "bouncing" near the gutter,
            // or at the end of a line since it causes flickering when updating the content size while scrolling.
            // However, we do allow updating the content size if the text view is scrolled far enough on
            // the y-axis as that means it will soon run out of text to display.
            let isBouncingAtGutter = contentOffset.x < -contentInset.left
            let isBouncingAtLineEnd = contentOffset.x > contentSize.width - frame.size.width + contentInset.right
            let isBouncingHorizontally = isBouncingAtGutter || isBouncingAtLineEnd
            let isCriticalUpdate = contentOffset.y > contentSize.height - frame.height * 1.5
            let isScrolling = isDragging || isDecelerating
            if !isBouncingHorizontally || isCriticalUpdate || !isScrolling {
                hasPendingContentSizeUpdate = false
                // Defer contentSize/contentOffset mutation out of layoutSubviews —
                // mutating scroll metrics mid-pass trips Update Constraints in Window.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let preferred = self.preferredContentSize
                    let oldContentOffset = self.contentOffset
                    if self.contentSize != preferred {
                        self.contentSize = preferred
                        self.adjustContentOffset(to: oldContentOffset)
                    }
                    self.clampContentOffsetToContent(includingHorizontal: !isScrolling)
                    self.setNeedsLayout()
                }
            }
        }
    }

    /// Pulls `contentOffset` back inside the scrollable range once the size is known. A caret
    /// reveal made while the view is still short (a restored session applies its selection before
    /// the window has its final height) scrolls the last line to the top; nothing moved it back
    /// when the view grew, so a short file opened blank until the first scroll. The same happens
    /// sideways: a reveal in a view narrower than the gutter plus a few characters (a pane before
    /// its first real layout) scrolls the text under the gutter, where it stayed once every line
    /// fit. `includingHorizontal` is false during a scroll gesture, so a horizontal bounce is not
    /// cut short; the content width only shrinks when the longest line does.
    private func clampContentOffsetToContent(includingHorizontal: Bool) {
        let clampedX = includingHorizontal
            ? min(max(contentOffset.x, minimumContentOffset.x), maximumContentOffset.x)
            : contentOffset.x
        let clampedY = min(max(contentOffset.y, minimumContentOffset.y), maximumContentOffset.y)
        guard clampedX != contentOffset.x || clampedY != contentOffset.y else {
            return
        }
        adjustContentOffset(to: CGPoint(x: clampedX, y: clampedY))
    }

    /// Moves the offset for the view's own reasons (a clamp, revealing a range) rather than as a
    /// scroll request, so a caret reveal still waiting for its turn is not cancelled.
    private func adjustContentOffset(to offset: CGPoint, animationDuration: TimeInterval = 0) {
        let hasScrolled = textInputView.hasScrolledSinceSelectionChange
        setContentOffset(offset, animationDuration: animationDuration)
        textInputView.hasScrolledSinceSelectionChange = hasScrolled
    }

    private func syncContentSizeIfNeeded() {
        let preferred = preferredContentSize
        guard contentSize != preferred else {
            return
        }
        let preservedOffset = contentOffset
        contentSize = preferred
        adjustContentOffset(to: preservedOffset)
    }

    private func applyEffectiveTextContainerInset() {
        var effectiveInset = configuredTextContainerInset
        if isTypewriterScrollingEnabled {
            let viewportHeight = max(frame.height - adjustedContentInset.top - adjustedContentInset.bottom, 0)
            effectiveInset.top += TypewriterScrollingPolicy.requiredTopOverscroll(
                viewportHeight: viewportHeight,
                anchorFraction: typewriterAnchorFraction
            )
        }
        textInputView.textContainerInset = effectiveInset
    }

    private func applyDistractionFreeChromeVisibility(_ isVisible: Bool, duration requestedDuration: TimeInterval) {
        // Reduce Motion turns the fade into a cut; the host hears the same zero duration.
        let duration = MotionPreference.reduceMotion ? 0 : requestedDuration
        // Focus-driven fades only move host-owned chrome through the delegate below. The editor's
        // own gutter, minimap, find panel, sticky lines and scrollers stay visible unless
        // Distraction Free itself is on.
        if distractionFreePreference {
            let alpha: CGFloat = isVisible ? 1 : 0
            let chromeViews = [
                textInputView.gutterContainerView as NSView?,
                minimapView as NSView?,
                createdFindPanelController?.panelView,
                stickyLinesController.view
            ].compactMap { $0 }
            if duration > 0 {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = duration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    for view in chromeViews {
                        view.animator().alphaValue = alpha
                    }
                }
            } else {
                for view in chromeViews {
                    view.alphaValue = alpha
                }
            }
            // The scrollers manage their own auto-hide opacity, so they follow the chrome through a
            // suppression flag instead of being faded directly.
            scrollerOverlay.setChromeVisible(isVisible, duration: duration)
        }
        editorDelegate?.textView(
            self,
            didChangeDistractionFreeChromeVisibility: isVisible,
            transitionDuration: duration
        )
    }

    // Typewriter anchoring: see TypewriterScrollingPolicy.
    private func justScrollRangeToVisible(_ range: NSRange, animateTypewriter: Bool = false) {
        // Layout publishes `contentSize` on the next turn, so a reveal in the same
        // turn would clamp against an empty document and stay at the top.
        syncContentSizeIfNeeded()
        if TypewriterScrollingPolicy.shouldAnchor(isTypewriterScrollingEnabled: isTypewriterScrollingEnabled,
                                                  isAutomaticScrollEnabled: isAutomaticScrollEnabled,
                                                  isSuspendedByUser: isTypewriterScrollingSuspendedByUser,
                                                  rangeLength: range.length) {
            if let offset = contentOffsetForTypewriterAnchor(at: range.lowerBound) {
                let now = ProcessInfo.processInfo.systemUptime
                let isRapidMove = now - lastTypewriterCaretMoveTime < 0.12
                lastTypewriterCaretMoveTime = now
                adjustContentOffset(to: offset, animationDuration: animateTypewriter && !isRapidMove ? 0.12 : 0)
                return
            }
        }
        let lowerBoundRect = textInputView.caretRect(at: range.lowerBound)
        let upperBoundRect = range.length == 0 ? lowerBoundRect : textInputView.caretRect(at: range.upperBound)
        let rectMinX = min(lowerBoundRect.minX, upperBoundRect.minX)
        let rectMaxX = max(lowerBoundRect.maxX, upperBoundRect.maxX)
        let rectMinY = min(lowerBoundRect.minY, upperBoundRect.minY)
        let rectMaxY = max(lowerBoundRect.maxY, upperBoundRect.maxY)
        let rect = CGRect(x: rectMinX, y: rectMinY, width: rectMaxX - rectMinX, height: rectMaxY - rectMinY)
        adjustContentOffset(to: contentOffsetForScrollingToVisibleRect(rect))
    }

    private func scrollLocationToVisible(_ location: Int, animateTypewriter: Bool = false) {
        let range = NSRange(location: location, length: 0)
        justScrollRangeToVisible(range, animateTypewriter: animateTypewriter)
    }

    /// Restarts the caret when this view is already first responder but ``isEditing`` is false.
    /// Focusing again cannot do it: the window treats an existing first responder as a no-op,
    /// which is how a read-only document used to leave the caret hidden permanently.
    private func beginCaretSessionIfFocused() {
        guard isSelectable, !isEditing, textInputView.window?.firstResponder === textInputView else {
            return
        }
        textInputViewWillBeginEditing(textInputView)
    }

    private func installEditableInteraction() {
        textInputView.setSelectionOverlayEnabled(true)
    }

    private func installNonEditableInteraction() {
        textInputView.setSelectionOverlayEnabled(false)
    }

    private func suspendTypewriterScrollingForUserInteraction() {
        guard isTypewriterScrollingEnabled else {
            return
        }
        isTypewriterScrollingSuspendedByUser = true
    }

    private func resumeTypewriterScrollingAfterKeyPress() {
        isTypewriterScrollingSuspendedByUser = false
    }

    private func reanchorTypewriterCaretIfNeeded() {
        guard isTypewriterScrollingEnabled, isAutomaticScrollEnabled else {
            return
        }
        guard !isTypewriterScrollingSuspendedByUser else {
            return
        }
        guard let selection = textInputView.selection, selection.length == 0 else {
            return
        }
        let location = selection.location
        DispatchQueue.main.async { [weak self] in
            self?.scrollLocationToVisible(location)
        }
    }

    private func scrollViewport(at offset: CGPoint) -> CGRect {
        var viewport = CGRect(x: offset.x, y: offset.y, width: frame.width, height: frame.height)
        viewport.origin.y += adjustedContentInset.top
        viewport.origin.x += adjustedContentInset.left + gutterWidth
        viewport.size.width -= adjustedContentInset.left + adjustedContentInset.right + gutterWidth
        viewport.size.height -= adjustedContentInset.top + adjustedContentInset.bottom
        return viewport
    }

    private func applyHorizontalScrollReveal(for rect: CGRect, viewport: CGRect, into contentOffset: inout CGPoint) {
        if rect.minX < viewport.minX {
            contentOffset.x -= viewport.minX - rect.minX
        } else if rect.maxX > viewport.maxX && rect.width <= viewport.width {
            contentOffset.x += rect.maxX - viewport.maxX
        } else if rect.maxX > viewport.maxX {
            contentOffset.x += rect.minX
        }
    }

    private func contentOffsetForTypewriterAnchor(at location: Int, fraction: CGFloat? = nil) -> CGPoint? {
        textInputView.prepareLineForDisplay(atLocation: location)
        guard let anchorY = textInputView.lineAnchorY(at: location) else {
            return nil
        }
        let caretRect = textInputView.caretRect(at: location)
        let viewport = scrollViewport(at: contentOffset)
        var newContentOffset = contentOffset
        applyHorizontalScrollReveal(for: caretRect, viewport: viewport, into: &newContentOffset)
        newContentOffset.y = anchorY - adjustedContentInset.top - viewport.height * (fraction ?? typewriterAnchorFraction)
        let cappedXOffset = min(max(newContentOffset.x, minimumContentOffset.x), maximumContentOffset.x)
        let cappedYOffset = min(max(newContentOffset.y, minimumContentOffset.y), maximumContentOffset.y)
        return CGPoint(x: cappedXOffset, y: cappedYOffset)
    }

    /// Computes a content offset to scroll to in order to reveal the specified rectangle.
    ///
    /// The function will return a rectangle that scrolls the text view a minimum amount while revealing as much as possible of the rectangle. It is not guaranteed that the entire rectangle can be revealed.
    /// - Parameter rect: The rectangle to reveal.
    /// - Returns: The content offset to scroll to.
    private func contentOffsetForScrollingToVisibleRect(_ rect: CGRect) -> CGPoint {
        let viewport = scrollViewport(at: contentOffset)
        var newContentOffset = contentOffset
        applyHorizontalScrollReveal(for: rect, viewport: viewport, into: &newContentOffset)
        if rect.minY < viewport.minY {
            newContentOffset.y -= viewport.minY - rect.minY
        } else if rect.maxY > viewport.maxY && rect.height <= viewport.height {
            // The end of the rectangle is not visible and the rect fits within the screen so we'll scroll to reveal the entire rect.
            newContentOffset.y += rect.maxY - viewport.maxY
        } else if rect.maxY > viewport.maxY {
            newContentOffset.y += rect.minY
        }
        let cappedXOffset = min(max(newContentOffset.x, minimumContentOffset.x), maximumContentOffset.x)
        let cappedYOffset = min(max(newContentOffset.y, minimumContentOffset.y), maximumContentOffset.y)
        return CGPoint(x: cappedXOffset, y: cappedYOffset)
    }
}

extension TextView {
    func resumeTypewriterScrollingAfterCaretRepositioning() {
        isTypewriterScrollingSuspendedByUser = false
    }
}

// MARK: - TextInputViewDelegate
extension TextView: TextInputViewDelegate {
    func textInputViewWillBeginEditing(_ view: TextInputView) {
        // Selectable read-only views still show a caret so keyboard navigation has a place
        // to land. Mutations are refused in ``textInputView(_:shouldChangeTextIn:replacementText:)``.
        guard isSelectable else {
            return
        }
        isEditing = true
        // If a developer is programmatically calling becomeFirstresponder() then we might not have a selected range.
        // We set the selectedRange instead of the selectedTextRange to avoid invoking any delegates.
        if textInputView.selection == nil {
            textInputView.selection = NSRange(location: 0, length: 0)
        }
        // Ensure selection is marked dirty without forcing a nested AppKit layout pass.
        textInputView.setNeedsLayout()
        installEditableInteraction()
    }

    func textInputViewDidBeginEditing(_ view: TextInputView) {
        editorDelegate?.textViewDidBeginEditing(self)
        for observer in focusObservers {
            observer(true)
        }
    }

    func textInputViewDidCancelBeginEditing(_ view: TextInputView) {
        isEditing = false
        installNonEditableInteraction()
    }

    func textInputViewDidEndEditing(_ view: TextInputView) {
        isEditing = false
        installNonEditableInteraction()
        editorDelegate?.textViewDidEndEditing(self)
        for observer in focusObservers {
            observer(false)
        }
    }

    func textInputViewDidChange(_ view: TextInputView) {
        textInputView.postAccessibilityValueChanged()
        editorFragmentPreview.dismiss()
        setNeedsLayout()
        if !isApplyingMirroredEdit, !isApplyingHistoryNavigation {
            navigationHistory.noteEdit(currentNavigationEntry())
        }
        if isAutomaticScrollEnabled, !isApplyingMirroredEdit, let newRange = textInputView.selection, newRange.length == 0 {
            let location = newRange.location
            DispatchQueue.main.async { [weak self] in
                self?.scrollLocationToVisible(location, animateTypewriter: true)
            }
        }
        if isMinimapShown {
            minimapView.setNeedsDisplayForContentChange()
        }
        createdFindPanelController?.refreshIfVisible()
        if let selection = textInputView.selection {
            highlightProviderCoordinator?.applyEdit(in: selection, delta: 0)
        }
        editorDelegate?.textViewDidChange(self)
    }

    func textInputViewDidChangeSelection(_ view: TextInputView) {
        textInputView.postAccessibilitySelectionChanged()
        if !isApplyingHistoryNavigation {
            navigationHistory.noteCursor(currentNavigationEntry())
        }
        highlightNavigationController.selectedRange = view.selection
        if isAutomaticScrollEnabled, !isApplyingMirroredEdit, let newRange = textInputView.selection, newRange.length == 0 {
            // Never mutate contentOffset synchronously from selection changes —
            // this often fires during layoutSubviews / setState from SwiftUI.
            let location = newRange.location
            DispatchQueue.main.async { [weak self] in
                // A scroll made after the caret moved is the newer request (a restored tab puts the
                // caret back, then the scroll position); revealing the caret now would undo it.
                guard let self, !self.textInputView.hasScrolledSinceSelectionChange else {
                    return
                }
                self.scrollLocationToVisible(location, animateTypewriter: true)
            }
        }
        editorDelegate?.textViewDidChangeSelection(self)
    }

    func textInputViewDidInvalidateContentSize(_ view: TextInputView) {
        errorStripeController.contentDidChange()
        if contentSize != view.contentSize {
            hasPendingContentSizeUpdate = true
            setNeedsLayout()
        }
    }

    func textInputViewDidRequestLayoutFlush(_ view: TextInputView) {
        guard !deferredInputLayoutFlushScheduled else {
            return
        }
        deferredInputLayoutFlushScheduled = true
        DispatchQueue.main.async { [weak self, weak view] in
            guard let self, let view else {
                return
            }
            self.deferredInputLayoutFlushScheduled = false

            // SwiftUI/AppKit can mark only the document view dirty after an edit. Drive the outer
            // scroll view first so its viewport and document frame are current, then synchronously
            // apply the content-size result produced by that pass and lay out once more. Presenting
            // before this outer pass is the Return/new-line bug: renderer state advances while the
            // fixed Metal overlay remains on the previous scroll geometry until a resize.
            self.setNeedsLayout()
            self.layoutSubtreeIfNeeded()
            self.syncContentSizeIfNeeded()
            self.setNeedsLayout()
            self.layoutSubtreeIfNeeded()
            view.performDeferredLayoutFlush()
        }
    }

    func textInputView(_ view: TextInputView, didRequestScrollBy delta: CGPoint) {
        let maximumX = max(max(contentSize.width, view.contentSize.width) - bounds.width, 0)
        let maximumY = max(max(contentSize.height, view.contentSize.height) - bounds.height, 0)
        // An axis with no delta keeps its offset, even one outside these limits (an inset, a bounce).
        let offset = CGPoint(x: delta.x == 0 ? contentOffset.x : min(max(contentOffset.x + delta.x, 0), maximumX),
                             y: delta.y == 0 ? contentOffset.y : min(max(contentOffset.y + delta.y, 0), maximumY))
        if offset != contentOffset {
            contentOffset = offset
        }
    }

    func textInputView(_ view: TextInputView, didProposeContentOffsetAdjustment contentOffsetAdjustment: CGPoint) {
        let isScrolling = isDragging || isDecelerating
        if contentOffsetAdjustment != .zero && isScrolling {
            // LayoutManager proposes this from inside layoutLinesInViewport —
            // never mutate contentOffset synchronously mid-layout.
            let adjustment = contentOffsetAdjustment
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let offset = self.contentOffset
                self.adjustContentOffset(to: CGPoint(x: offset.x + adjustment.x, y: offset.y + adjustment.y))
            }
        }
    }

    func textInputView(_ view: TextInputView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard isEditable else {
            return false
        }
        if !textInputView.isInsertingTypedText || textInputView.isRestoringPreviouslyDeletedText {
            // Only typing completes pairs and tags. The second case is an input method
            // inserting text to combine characters, for example to combine two Korean characters into one, and we do not want to interfere with that.
            return editorDelegate?.textView(self, shouldChangeTextIn: range, replacementText: text) ?? true
        } else if !tagAutoClosing.isEmpty, range.length == 0, text == ">" || text == "/",
                  applyTagAutoClosing(typed: text, at: range.location) {
            return false
        } else if let characterPair = characterPairs.first(where: { $0.trailing == text }),
                    skipInsertingTrailingComponent(of: characterPair, in: range) {
            return false
        } else if let characterPair = characterPairs.first(where: { $0.leading == text }), insertLeadingComponent(of: characterPair, in: range) {
            return false
        } else {
            return editorDelegate?.textView(self, shouldChangeTextIn: range, replacementText: text) ?? true
        }
    }

    func textInputViewDidChangeGutterWidth(_ view: TextInputView) {
        editorDelegate?.textViewDidChangeGutterWidth(self)
    }

    func textInputViewDidBeginFloatingCursor(_ view: TextInputView) {
        editorDelegate?.textViewDidBeginFloatingCursor(self)
    }

    func textInputViewDidEndFloatingCursor(_ view: TextInputView) {
        editorDelegate?.textViewDidEndFloatingCursor(self)
    }

    func textInputViewDidUpdateMarkedRange(_ view: TextInputView) {
        textInputView.enableSelectionCursorBlinks()
    }

    func textInputView(_ view: TextInputView, canReplaceTextIn highlightedRange: HighlightedRange) -> Bool {
        editorDelegate?.textView(self, canReplaceTextIn: highlightedRange) ?? false
    }

    func textInputView(_ view: TextInputView, replaceTextIn highlightedRange: HighlightedRange) {
        editorDelegate?.textView(self, replaceTextIn: highlightedRange)
    }

    func textInputViewIsSelectable(_ view: TextInputView) -> Bool {
        isSelectable
    }

    func textInputViewIsEditable(_ view: TextInputView) -> Bool {
        isEditable
    }

    func textInputView(_ view: TextInputView, didRequestSelectionInteraction enabled: Bool) {
        if enabled && isSelectable {
            textInputView.setSelectionOverlayEnabled(true)
        }
    }

    func textInputViewDidRequestToggleFindPanel(_ view: TextInputView, mode: FindPanelMode) {
        toggleFindPanel(mode: mode)
    }

    func textInputView(_ view: TextInputView, didRequestFindStepForward forward: Bool) {
        if forward {
            findNext()
        } else {
            findPrevious()
        }
    }

    func textInputView(_ view: TextInputView, shouldInterceptKeyDown event: NSEvent) -> Bool {
        if keyDownHandler?(event) == true {
            return true
        }
        for interceptor in keyDownInterceptors where interceptor(event) {
            return true
        }
        return false
    }

    func textInputView(_ view: TextInputView, didRequestAction action: EditorActionID) -> Bool {
        if let handler = editorActionHandler, handler(action) {
            return true
        }
        switch action {
        case .navigateBack:
            return navigateBack()
        case .navigateForward:
            return navigateForward()
        case .lastEditLocation:
            return goToLastEditLocation()
        case .nextChange:
            return goToChange(forward: true)
        case .previousChange:
            return goToChange(forward: false)
        default:
            return false
        }
    }

    func textInputView(_ view: TextInputView, didReceiveKeyDown event: NSEvent) {
        editorFragmentPreview.dismiss()
        distractionFreeController.typingDidBegin()
        if isTypewriterScrollingSuspendedByUser {
            resumeTypewriterScrollingAfterKeyPress()
        }
    }

    func textInputViewDidReceiveCaretRepositioningClick(_ view: TextInputView) {
        resumeTypewriterScrollingAfterCaretRepositioning()
        onCaretRepositioningClick?()
    }

    func textInputViewDidFinishSyntaxParse(_ view: TextInputView) {
        if isMinimapShown {
            minimapView.invalidateSyntaxColors()
            minimapView.setNeedsDisplayForContentChange()
        }
        editorDelegate?.textViewDidFinishSyntaxParse(self)
    }

    func textInputView(_ view: TextInputView, didChangeContent change: TextContentChange) {
        // A mirrored edit was already noted by the view it was typed in, which shares the history.
        if !isApplyingMirroredEdit,
           let end = textInputView.lineManager.linePosition(at: change.range.location + change.replacementText.utf16.count) {
            navigationHistory.noteLineChange(documentID: documentIdentifier,
                                             url: documentURL,
                                             at: change.start,
                                             removedLines: change.oldEnd.lineNumber - change.start.lineNumber,
                                             insertedLines: end.row - change.start.lineNumber)
        }
        editorDelegate?.textView(self, didChangeContent: change)
        for observer in contentChangeObservers {
            observer(change)
        }
    }
}

extension TextView {
    /// UTF-8 write of the live buffer. File-backed documents stream piece UTF-8; they do not
    /// materialize ``text``. Another encoding (or a byte-order mark) materializes the text to convert it,
    /// and throws ``DocumentWriteError/unrepresentableCharacters`` if a character does not fit.
    ///
    /// On success, inspect ``DocumentWriteResult/generationMatched``: if the user typed during
    /// the write this is `false` and the live buffer is ahead of `url`.
    ///
    /// `beforeCommit` runs off the main actor just before the new bytes replace the file; see
    /// ``DocumentWriteCommitCheck``.
    public func write(
        to url: URL,
        options: DocumentWriteOptions = .init(),
        beforeCommit: DocumentWriteCommitCheck? = nil,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> DocumentWriteResult {
        try await writeLock.acquire()
        defer { writeLock.release() }
        if Task.isCancelled {
            throw DocumentWriteError.cancelled
        }
        let integrity = textInputView.stringView.documentTextIntegrity()
        if integrity.blocksSave {
            throw DocumentWriteError.corruptText
        }
        let (source, generation, identity) = captureWriteSource()
        let footer: DocumentWriteFooter
        do {
            // Only a file that is the buffer's own UTF-8 can become the buffer's new backing store.
            let mapsResult: Bool
            if case .pieceTree = source { mapsResult = options.isPlainUTF8 } else { mapsResult = false }
            let writer = Task.detached(priority: .userInitiated) {
                try DocumentWriter.write(
                    source, to: url, options: options, integrity: integrity,
                    mapsResult: mapsResult, beforeCommit: beforeCommit, progress: progress
                )
            }
            footer = try await withTaskCancellationHandler {
                try await writer.value
            } onCancel: {
                writer.cancel()
            }
        } catch is CancellationError {
            throw DocumentWriteError.cancelled
        }
        return finishWrite(
            source: source, generation: generation, identity: identity, footer: footer,
            canCompact: options.isPlainUTF8
        )
    }

    private func captureWriteSource() -> (DocumentWriteSource, UInt64, ObjectIdentifier) {
        let stringView = textInputView.stringView
        let generation = stringView.contentGeneration
        let identity = ObjectIdentifier(stringView)
        if let snapshot = stringView.contentSnapshot() {
            return (.pieceTree(snapshot), generation, identity)
        }
        return (.contiguous(stringView.string as String), generation, identity)
    }

    private func finishWrite(
        source: DocumentWriteSource,
        generation: UInt64,
        identity: ObjectIdentifier,
        footer: DocumentWriteFooter,
        canCompact: Bool
    ) -> DocumentWriteResult {
        let live = textInputView.stringView
        let generationMatched = ObjectIdentifier(live) == identity && live.contentGeneration == generation
        var compacted = false
        // The buffer is re-based on the written file, which only works when the file is the buffer's
        // own UTF-8: another encoding or a byte-order mark moves every offset, and an on-save rule
        // (trimmed whitespace, rewritten line breaks) wrote different text.
        if generationMatched, canCompact, !footer.transformedText, case .pieceTree = source {
            if let mapping = footer.mapping, mapping.size == footer.utf8Length {
                live.compactPieceTree(mapping: mapping, footer: footer)
                compacted = true
            }
        }
        return DocumentWriteResult(
            wroteBytes: Int64(footer.utf8Length),
            generationMatched: generationMatched,
            compacted: compacted,
            savedTextDiffersFromBuffer: footer.transformedText
        )
    }
}

// MARK: - HighlightNavigationControllerDelegate
extension TextView: HighlightNavigationControllerDelegate {
    func highlightNavigationController(_ controller: HighlightNavigationController,
                                       shouldNavigateTo highlightNavigationRange: HighlightNavigationRange) {
        let range = highlightNavigationRange.range
        scrollRangeToVisible(range)
        textInputView.selectedTextRange = IndexedRange(range)
        _ = textInputView.becomeFirstResponder()
        if showMenuAfterNavigatingToHighlightedRange {
            textInputView.presentEditMenuForText(in: range)
        }
        switch highlightNavigationRange.loopMode {
        case .previousGoesToLast:
            editorDelegate?.textViewDidLoopToLastHighlightedRange(self)
        case .nextGoesToFirst:
            editorDelegate?.textViewDidLoopToFirstHighlightedRange(self)
        case .disabled:
            break
        }
    }
}

// MARK: - FindPanelTarget
extension TextView: FindPanelTarget {
    var findPanelTargetView: NSView {
        self
    }

    var findSelection: NSRange? {
        textInputView.selection
    }

    var findBufferVersion: (identity: ObjectIdentifier, generation: UInt64) {
        (stringViewObjectIdentifier, contentGeneration)
    }

    var findTextSource: any FindTextSource {
        makeFindTextSource()
    }

    func selectedTextForFind() -> String? {
        guard let range = textInputView.selection, range.length > 0 else {
            return nil
        }
        return textInputView.text(in: range)
    }

    func setSelectedRange(_ range: NSRange) {
        textInputView.selection = range
    }

    func revealFindMatch(_ range: NSRange) {
        scrollRangeToCenterIfNeeded(range)
    }

    func findPanelWillShow(panelHeight: CGFloat) {
        setFindPanelTopInset(panelHeight)
    }

    func findPanelWillHide(panelHeight: CGFloat) {
        setFindPanelTopInset(0)
    }

    /// Grows or shrinks the space reserved for the top-anchored find bar, translating
    /// `contentOffset` by exactly the change so already-visible text stays visible — pushed down
    /// (or back up) by the bar rather than left to scroll out from under it. Also covers the
    /// Find ↔ Replace mode toggle, which changes `panelHeight` while the bar is already showing,
    /// by reading the *current* `findPanelTopInset` rather than assuming a fresh open from zero.
    private func setFindPanelTopInset(_ newInset: CGFloat) {
        let delta = newInset - findPanelTopInset
        findPanelTopInset = newInset
        guard delta != 0 else {
            setNeedsLayout()
            return
        }
        let clampedY = min(max(contentOffset.y - delta, minimumContentOffset.y), maximumContentOffset.y)
        adjustContentOffset(to: CGPoint(x: contentOffset.x, y: clampedY))
        setNeedsLayout()
    }

    func findPanelModeDidChange(to mode: FindPanelMode) {
        setNeedsLayout()
    }
}

// MARK: - Code preview outside the editor frame

extension TextView {
    func updateEditorFragmentPreview(with event: NSEvent) {
        guard showsEditorFragmentPreview else {
            editorFragmentPreview.dismiss()
            return
        }
        editorFragmentPreview.mouseMoved(
            to: convert(event.locationInWindow, from: nil),
            showsImmediately: event.modifierFlags.contains(.option)
        )
    }

    func dismissEditorFragmentPreview() {
        editorFragmentPreview.dismiss()
    }

    func beginEditorFragmentPreviewDrag() {
        editorFragmentPreview.beginDrag()
    }

    func endEditorFragmentPreviewDrag() {
        editorFragmentPreview.endDrag()
    }

    func consumeEditorFragmentPreviewClick() -> Bool {
        guard showsEditorFragmentPreview else {
            return false
        }
        return editorFragmentPreview.consumeClick()
    }

    func consumeEditorFragmentPreviewScroll(deltaY: CGFloat) -> Bool {
        guard showsEditorFragmentPreview else {
            return false
        }
        return editorFragmentPreview.consumeScroll(deltaY: deltaY)
    }

    func editorFragmentHit(at point: CGPoint) -> EditorFragmentHit? {
        let hit = uncoveredEditorFragmentHit(at: point)
        // Tracking areas keep reporting the pointer while a host view covers the editor (Markdown
        // preview, JSON diagram, CSV table…), so only show code the user can actually point at.
        if hit != nil, isCoveredByAnotherView(at: point) {
            return nil
        }
        return hit
    }

    /// True when the topmost view under `point` (in this view's coordinates) is not part of this
    /// editor. Runs only over the minimap or scrollbar, never per keystroke.
    private func isCoveredByAnotherView(at point: CGPoint) -> Bool {
        guard let window, let contentView = window.contentView else {
            return false
        }
        let windowPoint = convert(point, to: nil)
        let hitPoint = contentView.superview?.convert(windowPoint, from: nil) ?? windowPoint
        guard let topmost = contentView.hitTest(hitPoint) else {
            return false
        }
        return !topmost.isDescendant(of: self)
    }

    private func uncoveredEditorFragmentHit(at point: CGPoint) -> EditorFragmentHit? {
        if isMinimapShown, !minimapView.isHidden, minimapView.frame.contains(point) {
            let local = minimapView.convert(point, from: self)
            guard let sample = minimapView.editorFragmentDocumentY(atLocalPoint: local) else {
                return nil
            }
            return editorFragmentHit(
                documentLineY: sample.documentY,
                isOnVisibleStrip: sample.isOnIndicator,
                stripFrame: minimapView.frame
            )
        }
        let scroller = scrollerOverlay.verticalScroller
        if showsScrollers, !scroller.isHidden, scroller.alphaValue > 0.01, scroller.frame.contains(point) {
            let localY = scroller.convert(point, from: self).y
            guard let sample = scroller.editorFragmentContentY(atLocalY: localY) else {
                return nil
            }
            return editorFragmentHit(
                documentLineY: sample.contentY - textInputView.textContainerInset.top,
                isOnVisibleStrip: sample.isOnKnob,
                stripFrame: scroller.frame
            )
        }
        return nil
    }

    func editorFragmentRowWindow(anchorRow: Int) -> EditorFragmentPreview.RowWindow {
        let manager = textInputView.lineManager
        return EditorFragmentPreview.rowWindow(anchorRow: anchorRow, lineCount: manager.lineCount) {
            manager.lineInfo(atRow: $0).lineHeight
        }
    }

    func editorFragmentPreviewContent(forRows rows: [Int]) -> EditorFragmentPreviewContent? {
        textInputView.editorFragmentPreviewContent(forRows: rows)
    }

    func editorFragmentAnchor(from row: Int, movingBy steps: Int) -> Int {
        let manager = textInputView.lineManager
        return EditorFragmentPreview.row(from: row, movingBy: steps, lineCount: manager.lineCount) {
            manager.lineInfo(atRow: $0).lineHeight
        }
    }

    var editorFragmentRowHeight: CGFloat {
        textInputView.stickyRowHeight
    }

    /// Puts the caret on `row` and scrolls so that line's top sits at `popupTop` in this view.
    func jumpToEditorFragment(row: Int, aligningWith popupTop: CGFloat) {
        let manager = textInputView.lineManager
        guard row >= 0, row < manager.lineCount else {
            return
        }
        recordNavigationCheckpoint()
        let line = manager.lineInfo(atRow: row)
        textInputView.prepareLineForDisplay(atLocation: line.location)
        textInputView.selection = NSRange(location: line.location, length: 0)
        let lineTop = textInputView.yPosition(ofRow: row)
        let targetY = EditorFragmentPreview.contentOffset(
            aligningLineTop: lineTop,
            withPopupTop: popupTop,
            minimum: minimumContentOffset.y,
            maximum: maximumContentOffset.y
        )
        contentOffset = CGPoint(x: contentOffset.x, y: targetY)
    }

    private func editorFragmentHit(documentLineY: CGFloat, isOnVisibleStrip: Bool, stripFrame: CGRect) -> EditorFragmentHit? {
        let manager = textInputView.lineManager
        guard manager.lineCount > 0, let row = manager.row(containingYOffset: documentLineY) else {
            return nil
        }
        let lineTop = textInputView.yPosition(ofRow: row)
        let visibleTop = contentOffset.y + adjustedContentInset.top
        let visibleHeight = max(bounds.height - adjustedContentInset.top - adjustedContentInset.bottom, 0)
        let onScreen = isOnVisibleStrip || EditorFragmentPreview.isOnScreen(
            lineTop: lineTop,
            visibleTop: visibleTop,
            visibleHeight: visibleHeight
        )
        return EditorFragmentHit(anchorRow: row, isOnScreen: onScreen, stripFrame: stripFrame)
    }
}

// MARK: - SearchControllerDelegate
extension TextView: SearchControllerDelegate {
    func searchController(_ searchController: SearchController, linePositionAt location: Int) -> LinePosition? {
        textInputView.lineManager.linePosition(at: location)
    }
}

// swiftlint:enable type_body_length
