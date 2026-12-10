import Foundation
@preconcurrency import AppKit
import EditorIntelligence
import simd
// swiftlint:disable file_length

@MainActor
protocol LayoutManagerDelegate: AnyObject {
    func layoutManager(_ layoutManager: LayoutManager, didProposeContentOffsetAdjustment contentOffsetAdjustment: CGPoint)
}

@MainActor
final class LayoutManager {
    weak var delegate: LayoutManagerDelegate?
    weak var gutterParentView: EditorView? {
        didSet {
            if gutterParentView != oldValue {
                setupViewHierarchy()
            }
        }
    }
    weak var textInputView: EditorView? {
        didSet {
            if textInputView != oldValue {
                setupViewHierarchy()
            }
        }
    }
    var lineManager: LineManager {
        didSet {
            if lineManager !== oldValue {
                foldRibbonView.lineManager = lineManager
                // `setState` replaces the line manager. The separator view holds it weakly, so
                // without this the y positions go nil and no hairline is ever produced.
                methodSeparatorView.lineManager = lineManager
                indentGuideView.lineManager = lineManager
                indentGuideView.needsDisplay = true
                methodSeparatorView.needsDisplay = true
                lineBackgroundView.lineManager = lineManager
                lineBackgroundView.needsDisplay = true
                // Same for the gutter columns: a stale weak reference draws no icons at all.
                gutterDecorationView.lineManager = lineManager
                gutterDecorationView.needsDisplay = true
                lineMarkerView.lineManager = lineManager
                lineMarkerView.needsDisplay = true
                gutterAnnotationView.lineManager = lineManager
                gutterAnnotationView.needsDisplay = true
                changeStripeView.lineManager = lineManager
                changeStripeView.needsDisplay = true
                // Lenses belong to the old document's rows.
                lineManager.rowTopInsets = codeVisionStore
                if !codeVisionStore.isEmpty {
                    codeVisionStore.replace(with: [])
                    onCodeVisionChanged?()
                }
                setNeedsLayout()
            }
        }
    }
    var stringView: StringView
    var scrollViewWidth: CGFloat = 0
    var viewport: CGRect = .zero
    var languageMode: InternalLanguageMode {
        didSet {
            if languageMode !== oldValue {
                for lineController in lineControllerStorage {
                    lineController.invalidateSyntaxHighlighter()
                    lineController.invalidateSyntaxHighlighting()
                }
            }
        }
    }
    var theme: Theme = DefaultTheme() {
        didSet {
            if theme !== oldValue {
                syncGutterBackgroundWithEditor()
                gutterBackgroundView.hairlineColor = theme.gutterHairlineColor
                gutterBackgroundView.hairlineWidth = theme.gutterHairlineWidth
                invisibleCharacterConfiguration.font = theme.font
                invisibleCharacterConfiguration.textColor = theme.invisibleCharactersColor
                gutterSelectionBackgroundView.backgroundColor = theme.selectedLinesGutterBackgroundColor
                lineSelectionBackgroundView.backgroundColor = theme.selectedLineBackgroundColor
                syncMethodSeparatorHairline(
                    color: pageGuideView?.hairlineColor,
                    width: pageGuideView?.hairlineWidth ?? 0
                )
                applyFoldRibbonTheme()
                applyGutterAnnotationTheme()
                for lineController in lineControllerStorage {
                    lineController.theme = theme
                    lineController.estimatedLineFragmentHeight = theme.font.totalLineHeight
                    lineController.invalidateSyntaxHighlighting()
                }
                if theme.font != oldValue.font {
                    // Drop the old face's tiles from the shared glyph atlas; the re-typeset above
                    // makes every visible fragment re-extract with the new font.
                    metalRenderer?.handleThemeFontChange(previousFont: oldValue.font as CTFont)
                    if let scale = metalCanvasView?.effectiveBackingScale {
                        metalRenderer?.prewarm(font: theme.font as CTFont, scale: scale)
                    }
                }
                // Dirty only — never layoutIfNeeded here. Theme is assigned from
                // setState during SwiftUI updateNSView; sync layout aborts AppKit.
                setNeedsLayout()
                setNeedsLayoutLineSelection()
            }
        }
    }
    var isEditing = false {
        didSet {
            if isEditing != oldValue {
                updateShownViews()
                updateLineNumberColors()
            }
        }
    }
    var showLineNumbers = false {
        didSet {
            if showLineNumbers != oldValue {
                updateGutterDecorationPlacement()
                updateShownViews()
                setNeedsLayout()
            }
        }
    }
    var showFoldingRibbon = false {
        didSet {
            if showFoldingRibbon != oldValue {
                updateShownViews()
                setNeedsLayout()
            }
        }
    }
    weak var foldingModel: FoldingModel? {
        didSet {
            foldRibbonView.foldingModel = foldingModel
        }
    }
    weak var codeFoldingManager: CodeFoldingManager?
    /// Rows of the block the caret is in; drawn as a bar in the fold ribbon.
    var scopeHighlightRows: ClosedRange<Int>? {
        didSet { foldRibbonView.scopeRows = scopeHighlightRows }
    }
    weak var focusModeController: FocusModeController?
    var lineSelectionDisplayType: LineSelectionDisplayType = .disabled {
        didSet {
            if lineSelectionDisplayType != oldValue {
                setNeedsLayoutLineSelection()
                updateShownViews()
            }
        }
    }
    var isLineWrappingEnabled = true
    /// Spacing around the text. The left-side spacing defines the distance between the text and the gutter.
    var textContainerInset: NSEdgeInsets = .zero
    var safeAreaInsets: NSEdgeInsets = .zero
    var selectedRange: NSRange? {
        didSet {
            if selectedRange != oldValue {
                updateShownViews()
            }
        }
    }
    var lineHeightMultiplier: CGFloat = TextView.defaultLineHeightMultiplier
    var constrainingLineWidth: CGFloat {
        if isLineWrappingEnabled {
            return scrollViewWidth - leadingLineSpacing - textContainerInset.right - safeAreaInsets.left - safeAreaInsets.right
        } else {
            // Rendering multiple very long lines is very expensive. In order to let the editor remain useable,
            // we set a very high maximum line width when line wrapping is disabled.
            return 10_000
        }
    }
    var markedRange: NSRange? {
        didSet {
            if markedRange != oldValue {
                updateMarkedTextOnVisibleLines()
            }
        }
    }

    // MARK: - Views
    let gutterContainerView = GutterContainerView()
    /// Transparent Metal host. Sits behind `linesContainerView` while Metal is off, in front of it
    /// (where the fragment views would be) once Metal is the active paint backend. Owned by
    /// `TextInputView`.
    weak var metalCanvasView: MetalTextCanvasView? {
        didSet {
            if metalCanvasView !== oldValue {
                setupViewHierarchy()
            }
        }
    }
    weak var pageGuideView: PageGuideView?
    private(set) var paintBackend: LinePaintBackend
    private let cgPaintBackend: CGLinePaintBackend
    private var metalRenderer: MetalRenderer?
    /// `true` when `paintBackend` is the Metal renderer. Flipped by `setMetalRenderingActive(_:)`.
    private(set) var isMetalRenderingActive = false
    private var metalRasterRetryCount = 0
    /// Viewport at the last Metal present, so a scroll or a resize presents in the same frame as the
    /// gutter and the canvas's new bounds.
    private var lastPresentedViewport: CGRect?
    private static let maxMetalRasterRetries = 40
    /// Lines touched by the latest edit; layout highlights these synchronously so keystrokes
    /// keep syntax colours instead of flashing default `theme.textColor` until async work lands.
    /// Inlay hints of the whole document, sorted by offset (see ``InlayHintIndex/normalized(_:)``).
    /// Lines pick theirs up as they are laid out; setting this re-typesets the lines that had
    /// different ones.
    private(set) var inlayHints: [InlayHint] = []
    private var measuredInlayWidths: [String: CGFloat] = [:]

    func setInlayHints(_ hints: [InlayHint], editedLines: Set<DocumentLineNode>? = nil) {
        guard inlayHints != hints else { return }
        inlayHints = hints
        if let editedLines {
            // An edit rebases absolute offsets. Whole lines that moved retain their local
            // geometry, so only the edited line controllers need to be refreshed here.
            refreshInlayHints(on: editedLines.lazy.compactMap { self.lineControllerStorage[$0.id] })
        } else {
            refreshInlayHints(on: lineControllerStorage)
        }
    }

    /// Font and colors of the hints. A change re-typesets the lines that have hints, since their
    /// width depends on the font.
    var inlayHintAppearance: InlayHintAppearance = .standard {
        didSet {
            guard inlayHintAppearance != oldValue else { return }
            measuredInlayWidths.removeAll(keepingCapacity: true)
            codeVisionStore.rowHeight = Self.codeVisionRowHeight(for: inlayHintAppearance)
            if !codeVisionStore.isEmpty {
                refreshCodeVisionInsetsOnLoadedLines()
            }
            guard !inlayHints.isEmpty else { return }
            refreshInlayHints(on: lineControllerStorage)
        }
    }

    // MARK: - Code vision

    /// The lenses above declarations. Their lines are taller by ``CodeVisionStore/rowHeight``.
    let codeVisionStore = CodeVisionStore()
    /// Called when the lenses changed, moved or went, so the view that draws them updates.
    var onCodeVisionChanged: (() -> Void)?

    /// Room for one line of lens text in the hint font.
    static func codeVisionRowHeight(for appearance: InlayHintAppearance) -> CGFloat {
        ceil(appearance.font.lineHeight) + 6
    }

    var hasCodeVision: Bool {
        !codeVisionStore.isEmpty
    }

    func setCodeVision(_ lenses: [CodeVisionStore.Lens]) {
        guard !(lenses.isEmpty && codeVisionStore.isEmpty) else { return }
        codeVisionStore.rowHeight = Self.codeVisionRowHeight(for: inlayHintAppearance)
        codeVisionStore.replace(with: lenses)
        refreshCodeVisionInsetsOnLoadedLines()
        onCodeVisionChanged?()
    }

    /// Moves the lenses through an edit; see ``CodeVisionStore/applyEdit(_:)``.
    func applyCodeVisionEdit(_ edit: GutterLineMarkerEdit) {
        if codeVisionStore.applyEdit(edit) {
            // A line that only moved took its lens with it, so only the lines the edit wrote (and the one
            // after, which a break at a line start hands the declaration to) can have gained or lost one.
            // Looking them up by row keeps this the size of the edit, not of the lines loaded.
            let first = max(0, edit.startRow)
            let last = min(lineManager.lineCount - 1, first + max(0, edit.insertedRows) + 1)
            if first <= last {
                refreshCodeVisionInsets(on: (first ... last).lazy.compactMap { row in
                    self.lineControllerStorage[self.lineManager.lineID(atRow: row)]
                })
            }
            onCodeVisionChanged?()
        }
    }

    /// Loaded lines whose lens room does not match their row (tests).
    var codeVisionInsetMismatchesForTesting: [Int] {
        lineControllerStorage.compactMap { controller in
            let row = controller.line.index
            return controller.topInset == codeVisionStore.inset(forRow: row) ? nil : row
        }.sorted()
    }

    /// The caret row's inline completion room: extra ghost lines drawn under it.
    private var inlineCompletionInset: (row: Int, height: CGFloat)?

    /// Reserves (or, with `row == nil`, releases) room under one row for an inline
    /// completion's extra lines. The following rows shift through the normal
    /// height-change layout path.
    func setInlineCompletionInset(row: Int?, extraLineCount: Int) {
        guard let row, extraLineCount > 0 else {
            if inlineCompletionInset != nil {
                inlineCompletionInset = nil
                refreshInlineInsetsOnLoadedLines()
            }
            return
        }
        // One extra line is as tall as the caret line's own fragments.
        var fragmentHeight = lineManager.estimatedLineHeight
        for lineController in lineControllerStorage where lineController.line.index == row {
            fragmentHeight = lineController.lineHeight - lineController.topInset - lineController.bottomInset
        }
        let next = (row: row, height: fragmentHeight * CGFloat(extraLineCount))
        if inlineCompletionInset?.row != next.row || inlineCompletionInset?.height != next.height {
            inlineCompletionInset = next
            refreshInlineInsetsOnLoadedLines()
        }
    }

    private func refreshInlineInsetsOnLoadedLines() {
        var changedLineIDs: Set<DocumentLineNodeID> = []
        for lineController in lineControllerStorage {
            let line = lineController.line
            let inset = inlineCompletionInset?.row == line.index ? (inlineCompletionInset?.height ?? 0) : 0
            if inset != lineController.bottomInset {
                lineController.bottomInset = inset
                changedLineIDs.insert(line.id)
            }
        }
        if !changedLineIDs.isEmpty { redisplayLines(withIDs: changedLineIDs) }
        setNeedsLayout()
        textInputView?.setNeedsLayout()
    }

    /// Gives every loaded line the room its row needs: lines that gained a lens grow, lines that lost
    /// one shrink, and each is laid out again.
    private func refreshCodeVisionInsetsOnLoadedLines() {
        refreshCodeVisionInsets(on: lineControllerStorage)
    }

    private func refreshCodeVisionInsets(on controllers: some Sequence<LineController>) {
        var changedLineIDs: Set<DocumentLineNodeID> = []
        for lineController in controllers {
            let line = lineController.line
            let inset = codeVisionStore.inset(forRow: line.index)
            if inset != lineController.topInset {
                lineController.topInset = inset
                changedLineIDs.insert(line.id)
            }
        }
        if !changedLineIDs.isEmpty { redisplayLines(withIDs: changedLineIDs) }
        setNeedsLayout()
        // The input view only walks its viewport when it is flagged; the lines just changed height.
        textInputView?.setNeedsLayout()
    }

    /// The room of the inlay hint in front of the character at `location`, or 0. At the first
    /// character of a line the chip sits in the line's leading inset instead of after the previous
    /// glyph, but the caret still stops in front of it and then behind it, so it counts here too.
    func inlayHintWidth(atLocation location: Int) -> CGFloat {
        var low = 0
        var high = inlayHints.count
        while low < high {
            let mid = (low + high) / 2
            if inlayHints[mid].utf16Offset < location { low = mid + 1 } else { high = mid }
        }
        guard low < inlayHints.count, inlayHints[low].utf16Offset == location else { return 0 }
        // Ghost text takes no caret room: any caret move dismisses it, so ←/→ never step over it.
        if inlayHints[low].kind == .inlineCompletion { return 0 }
        return measuredWidth(for: inlayHints[low])
    }

    private func measuredWidth(for hint: InlayHint) -> CGFloat {
        if hint.kind == .inlineCompletion { return inlayHintAppearance.inlineTextWidth(of: hint.label) }
        let width: CGFloat
        if let cached = measuredInlayWidths[hint.label] {
            width = cached
        } else {
            width = inlayHintAppearance.width(of: hint.label)
            if measuredInlayWidths.count >= 512 { measuredInlayWidths.removeAll(keepingCapacity: true) }
            measuredInlayWidths[hint.label] = width
        }
        let extraPadding = (hint.paddingLeft ? 1 : 0) + (hint.paddingRight ? 1 : 0)
        return width + CGFloat(extraPadding) * InlayHintAppearance.trailingGap
    }

    func inlayHints(forLineAt location: Int, length: Int) -> [LineInlayHint] {
        var local = InlayHintIndex.localHints(
            in: inlayHints, lineLocation: location, lineLength: length,
            appearance: inlayHintAppearance, measure: measuredWidth(for:)
        )
        if let hovered = hoveredInlayPart, let position = local.firstIndex(where: {
            $0.kind != .inlineCompletion && location + $0.localOffset == hovered.anchor
        }) {
            local[position].underlinedLabelRange = hovered.range
        }
        return local
    }

    /// The linked label part under the pointer while ⌘ is held: the chip's anchor and the part's range in the
    /// label. The part is drawn underlined; setting it redraws the lines concerned and nothing else.
    var hoveredInlayPart: (anchor: Int, range: NSRange)? {
        didSet {
            guard hoveredInlayPart?.anchor != oldValue?.anchor || hoveredInlayPart?.range != oldValue?.range else { return }
            let touched = [oldValue?.anchor, hoveredInlayPart?.anchor].compactMap { $0 }
            guard !touched.isEmpty else { return }
            refreshInlayHints(on: lineControllerStorage.filter { controller in
                touched.contains { $0 >= controller.line.location && $0 <= controller.line.location + controller.line.data.length }
            })
        }
    }

    private func refreshInlayHints(on controllers: some Sequence<LineController>) {
        var changedLineIDs: Set<DocumentLineNodeID> = []
        for lineController in controllers {
            let line = lineController.line
            let local = inlayHints(forLineAt: line.location, length: line.data.length)
            if local != lineController.inlayHints {
                lineController.inlayHints = local
                changedLineIDs.insert(line.id)
            }
        }
        if !changedLineIDs.isEmpty { redisplayLines(withIDs: changedLineIDs) }
        setNeedsLayout()
    }
    private var recentlyEditedLineIDs: Set<DocumentLineNodeID> = []
    private var lineNumberLabelReuseQueue = ViewReuseQueue<DocumentLineNodeID, LineNumberView>(hidesQueuedViews: true)
    private var visibleLineIDs: Set<DocumentLineNodeID> = []
    /// Test hook — the lines laid out for the current viewport.
    var visibleLineIDsForTesting: Set<DocumentLineNodeID> { visibleLineIDs }
    var currentlyVisibleLineIDs: Set<DocumentLineNodeID> { visibleLineIDs }
    private let linesContainerView = EditorView()
    private let gutterBackgroundView = GutterBackgroundView()
    private let lineNumbersContainerView = EditorView()
    private let gutterSelectionBackgroundView = EditorView()
    private let lineSelectionBackgroundView = EditorView()
    private let foldRibbonView = FoldRibbonView()
    private let gutterDecorationView = GutterDecorationView()
    var gutterDecorations: [GutterDecoration] = [] {
        didSet {
            updateGutterDecorationPlacement()
        }
    }
    /// Bookmarks, drawn in the decoration column with ``gutterDecorations`` but owned separately.
    var gutterBookmarks: [GutterBookmark] = [] {
        didSet {
            installDecorationClickRouting()
            updateGutterDecorationPlacement()
        }
    }
    /// Called with the bookmark whose icon was clicked.
    var gutterBookmarkHandler: ((GutterBookmark) -> Void)?
    /// Called with every bookmark after an edit moved or dropped some.
    var gutterBookmarksDidMove: (([GutterBookmark]) -> Void)?
    /// The decorations drawn in place of a line number, by 1-based line.
    private var lineNumberDecorations: [Int: GutterDecoration] = [:]
    /// Keeps the decoration column (and so the text's x position) while there are no decorations.
    var alwaysShowGutterDecorationColumn = false {
        didSet {
            if alwaysShowGutterDecorationColumn != oldValue {
                updateGutterDecorationColumnVisibility()
            }
        }
    }
    var gutterDecorationHandler: ((Int) -> Void)? {
        didSet {
            installDecorationClickRouting()
        }
    }
    /// A click on the decoration column goes to the bookmark on that line unless the host has an
    /// icon of its own there; the line-marker column (run buttons) always goes to the host.
    private func installDecorationClickRouting() {
        lineMarkerView.onDecorationClicked = gutterDecorationHandler
        guard !gutterBookmarks.isEmpty else {
            gutterDecorationView.onLineClicked = gutterDecorationHandler
            return
        }
        gutterDecorationView.onLineClicked = { [weak self] line in
            guard let self else { return }
            let hostHasIcon = self.gutterDecorations.contains { $0.line == line && $0.placement != .lineMarkerColumn }
            if !hostHasIcon, let bookmark = self.gutterBookmarks.first(where: { $0.line == line }) {
                self.gutterBookmarkHandler?(bookmark)
            } else {
                self.gutterDecorationHandler?(line)
            }
        }
    }
    var hasGutterDecorations: Bool {
        !gutterDecorations.isEmpty || !gutterBookmarks.isEmpty
    }
    /// Called with every decoration after an edit moved or dropped some.
    var gutterDecorationsDidMove: (([GutterDecoration]) -> Void)?

    /// Moves the decorations through a line-break edit, with the line markers' rules. Bounded by
    /// the number of decorations (a file's breakpoints and run buttons), not by the document.
    func applyGutterDecorationEdit(_ edit: GutterLineMarkerEdit) {
        var changed = false
        var moved: [GutterDecoration] = []
        moved.reserveCapacity(gutterDecorations.count)
        for decoration in gutterDecorations {
            guard let row = edit.newRow(forRow: decoration.line - 1) else {
                changed = true
                continue
            }
            if row + 1 != decoration.line {
                changed = true
                moved.append(decoration.moved(toLine: row + 1))
            } else {
                moved.append(decoration)
            }
        }
        if changed {
            gutterDecorations = moved
            gutterDecorationsDidMove?(moved)
        }
        applyGutterBookmarkEdit(edit)
    }

    /// Moves the bookmarks through the same edit; one on a deleted line is dropped.
    private func applyGutterBookmarkEdit(_ edit: GutterLineMarkerEdit) {
        guard !gutterBookmarks.isEmpty else { return }
        var changed = false
        var moved: [GutterBookmark] = []
        moved.reserveCapacity(gutterBookmarks.count)
        for bookmark in gutterBookmarks {
            guard let row = edit.newRow(forRow: bookmark.line - 1) else {
                changed = true
                continue
            }
            if row + 1 != bookmark.line {
                changed = true
                moved.append(bookmark.moved(toLine: row + 1))
            } else {
                moved.append(bookmark)
            }
        }
        guard changed else { return }
        gutterBookmarks = moved
        gutterBookmarksDidMove?(moved)
    }

    /// Clicks in the line-number column, and in the decoration column away from a decoration.
    var gutterLineClickHandler: ((GutterLineClick) -> Bool)? {
        didSet {
            gutterDecorationView.onGutterLineClicked = gutterLineClickHandler
            lineMarkerView.onGutterLineClicked = gutterLineClickHandler
        }
    }
    private var showsGutterDecorationColumn: Bool {
        alwaysShowGutterDecorationColumn || !gutterDecorationView.decorations.isEmpty
    }
    /// Splits the decorations between the decoration column, the line numbers they replace and the
    /// line-marker column. Without line numbers the line-number ones go in the decoration column.
    private func updateGutterDecorationPlacement() {
        var columnDecorations: [GutterDecoration] = []
        var lineNumberDecorations: [Int: GutterDecoration] = [:]
        var markerColumnDecorations: [GutterDecoration] = []
        for decoration in gutterDecorations + gutterBookmarks.map(\.decoration) {
            switch decoration.placement {
            case .lineNumber where showLineNumbers:
                if lineNumberDecorations[decoration.line] == nil {
                    lineNumberDecorations[decoration.line] = decoration
                }
            case .lineMarkerColumn:
                markerColumnDecorations.append(decoration)
            case .decorationColumn, .lineNumber:
                columnDecorations.append(decoration)
            }
        }
        self.lineNumberDecorations = lineNumberDecorations
        gutterDecorationView.decorations = columnDecorations
        updateGutterDecorationColumnVisibility()
        // Stable, so the first decoration on a line is the one shown.
        let sortedMarkerColumnDecorations = markerColumnDecorations.enumerated()
            .sorted { ($0.element.line, $0.offset) < ($1.element.line, $1.offset) }
            .map(\.element)
        if sortedMarkerColumnDecorations != lineMarkerView.decorations {
            lineMarkerView.decorations = sortedMarkerColumnDecorations
            updateLineMarkerColumnWidth()
            lineMarkerView.isHidden = !showsLineMarkerColumn
        }
    }
    private func updateGutterDecorationColumnVisibility() {
        gutterWidthService.showGutterDecorations = showsGutterDecorationColumn
        gutterDecorationView.isHidden = !showsGutterDecorationColumn
        setNeedsLayout()
    }

    /// The 1-based line beside `point` (in this view's content coordinates) when the point is in
    /// the gutter, level with a line. The interactive columns (ribbon, markers, annotations) take
    /// their own clicks before they get here.
    func gutterLine(at point: CGPoint) -> Int? {
        let x = point.x - viewport.minX
        guard x >= 0, x < totalGutterWidth else { return nil }
        let y = point.y - textContainerInset.top
        guard y >= 0, let row = lineManager.row(containingYOffset: y) else { return nil }
        guard y < lineManager.yPosition(ofRow: row) + lineManager.lineInfo(atRow: row).lineHeight else { return nil }
        return row + 1
    }
    private let gutterAnnotationView = GutterAnnotationView()
    var hasGutterAnnotations: Bool {
        !gutterAnnotationView.store.isEmpty
    }

    /// Replaces the annotation column's rows (`annotations[0]` is line 1); see ``GutterAnnotation``.
    func setGutterAnnotations(_ annotations: [GutterAnnotation?], edited: GutterAnnotation?) {
        guard !(annotations.isEmpty && !hasGutterAnnotations) else { return }
        gutterAnnotationView.store.replace(with: annotations, edited: edited)
        gutterAnnotationsDidChange()
    }

    /// A click on an annotated row of the annotation column; return `true` when handled.
    var gutterAnnotationClickHandler: ((GutterAnnotationClick) -> Bool)? {
        get { gutterAnnotationView.onClick }
        set { gutterAnnotationView.onClick = newValue }
    }

    /// The pointer moved onto another annotation, or off the column (`nil`).
    var gutterAnnotationHoverHandler: ((GutterAnnotationClick?) -> Void)? {
        get { gutterAnnotationView.onHover }
        set { gutterAnnotationView.onHover = newValue }
    }

    /// The annotation id whose rows are drawn highlighted; repaints only.
    var highlightedGutterAnnotationID: Int? {
        get { gutterAnnotationView.highlightedID }
        set { gutterAnnotationView.highlightedID = newValue }
    }

    /// Test hook: the annotation shown for a 0-based row.
    func gutterAnnotation(atRow row: Int) -> GutterAnnotation? {
        gutterAnnotationView.store.annotation(atRow: row)
    }

    func clearGutterAnnotations() {
        guard hasGutterAnnotations else { return }
        gutterAnnotationView.store.clear()
        gutterAnnotationsDidChange()
    }

    /// Moves the annotations through an edit; see ``GutterAnnotationStore/applyEdit(_:)``.
    func applyGutterAnnotationEdit(_ edit: GutterLineMarkerEdit) {
        if gutterAnnotationView.store.applyEdit(edit) {
            gutterAnnotationView.needsDisplay = true
        }
    }

    private func gutterAnnotationsDidChange() {
        // Rows changed under a hover the host may be showing a popover for.
        gutterAnnotationView.endHover()
        gutterAnnotationView.needsDisplay = true
        gutterAnnotationView.isHidden = !hasGutterAnnotations
        updateGutterAnnotationColumnWidth()
        setNeedsLayout()
    }

    private func updateGutterAnnotationColumnWidth() {
        gutterWidthService.annotationColumnWidth = GutterAnnotationView.columnWidth(
            for: gutterAnnotationView.store.distinctAnnotations, font: gutterAnnotationView.font)
    }

    private func applyGutterAnnotationTheme() {
        let font = theme.lineNumberFont
        gutterAnnotationView.font = font
        gutterAnnotationView.textColor = theme.lineNumberColor
        if hasGutterAnnotations { updateGutterAnnotationColumnWidth() }
    }
    private let changeStripeView = GutterChangeView()
    /// Reserves the change-stripe column even when the file is clean, so the text does not jump
    /// when the first change arrives.
    var showsGutterChangeStripe = false {
        didSet {
            if showsGutterChangeStripe != oldValue {
                updateChangeStripeWidth()
                changeStripeView.isHidden = !showsGutterChangeStripe
                setNeedsLayout()
            }
        }
    }
    var gutterChanges: [GutterChange] {
        changeStripeView.store.changes
    }

    func setGutterChanges(_ changes: [GutterChange]) {
        changeStripeView.store.replace(with: changes)
        changeStripeView.changesDidChange()
    }

    func clearGutterChanges() {
        guard !changeStripeView.store.isEmpty else { return }
        changeStripeView.store.clear()
        changeStripeView.changesDidChange()
    }

    func applyGutterChangeEdit(_ edit: GutterLineMarkerEdit) {
        if changeStripeView.store.applyEdit(edit) {
            changeStripeView.changesDidChange()
        }
    }

    private func updateChangeStripeWidth() {
        gutterWidthService.changeStripeWidth = showsGutterChangeStripe ? GutterChangeView.columnWidth : 0
    }
    private let lineMarkerView = GutterLineMarkerView()
    private var lineMarkerContentHeight: CGFloat = 0
    private var gutterAnnotationContentHeight: CGFloat = 0
    private var lineMarkerStore: GutterLineMarkerStore {
        lineMarkerView.store
    }
    var lineMarkers: [GutterLineMarker] {
        get { lineMarkerStore.markers }
        set {
            guard !(newValue.isEmpty && lineMarkerStore.isEmpty) else { return }
            lineMarkerStore.replace(with: newValue)
            lineMarkersDidChange()
        }
    }
    var hasLineMarkers: Bool {
        !lineMarkerStore.isEmpty
    }
    /// Markers, or decorations placed in their column (run buttons).
    private var showsLineMarkerColumn: Bool {
        hasLineMarkers || !lineMarkerView.decorations.isEmpty
    }

    /// Moves the line markers through an edit; see ``GutterLineMarkerStore/applyEdit(_:)``.
    func applyLineMarkerEdit(_ edit: GutterLineMarkerEdit) {
        if lineMarkerStore.applyEdit(edit) {
            lineMarkersDidChange()
        }
    }

    /// Marker slots the column keeps while there are fewer (or no) markers, so the text does not
    /// move when markers computed later arrive.
    var reservedLineMarkerSlots = 0 {
        didSet {
            if reservedLineMarkerSlots != oldValue {
                updateLineMarkerColumnWidth()
                setNeedsLayout()
            }
        }
    }

    private func updateLineMarkerColumnWidth() {
        let decorationSlots = lineMarkerView.decorations.isEmpty ? 0 : 1
        let slots = min(max(lineMarkerStore.slotCount, reservedLineMarkerSlots, decorationSlots), GutterLineMarkerView.maximumSlots)
        gutterWidthService.lineMarkerColumnWidth = CGFloat(slots) * GutterLineMarkerView.slotWidth
    }

    private func lineMarkersDidChange() {
        lineMarkerView.markersDidChange()
        updateLineMarkerColumnWidth()
        lineMarkerView.isHidden = !showsLineMarkerColumn
        setNeedsLayout()
    }
    var gutterChangeClickHandler: ((GutterChangeClick) -> Void)? {
        didSet {
            guard let gutterChangeClickHandler else {
                changeStripeView.onChangeClicked = nil
                return
            }
            changeStripeView.onChangeClicked = { [weak changeStripeView] change, rect in
                guard let anchorView = changeStripeView else { return }
                gutterChangeClickHandler(GutterChangeClick(change: change, rect: rect, anchorView: anchorView))
            }
        }
    }

    var lineMarkerHandler: ((GutterLineMarker, CGRect) -> Void)? {
        didSet {
            guard let lineMarkerHandler else {
                lineMarkerView.onMarkerClicked = nil
                return
            }
            lineMarkerView.onMarkerClicked = { [weak lineMarkerView] marker, rect in
                lineMarkerHandler(marker, lineMarkerView?.convert(rect, to: nil) ?? rect)
            }
        }
    }
    let methodSeparatorView = MethodSeparatorView()
    let lineBackgroundView = LineBackgroundView()
    let indentGuideView = IndentGuideView()
    var showIndentGuides = false {
        didSet {
            if showIndentGuides != oldValue {
                updateShownViews()
                setNeedsLayout()
            }
        }
    }
    /// Columns per indentation level, and the width of one column, for the guides.
    func configureIndentGuides(tabWidth: Int, characterWidth: CGFloat, color: NSColor) {
        indentGuideView.tabWidth = max(tabWidth, 1)
        indentGuideView.levelWidth = characterWidth * CGFloat(max(tabWidth, 1))
        indentGuideView.guideColor = color
    }
    /// Measured width of ``pageGuideColumn`` characters; used to cap method separators at the margin.
    var pageGuideColumnOffset: CGFloat = 0
    var showMethodSeparators = false {
        didSet {
            if showMethodSeparators != oldValue {
                updateShownViews()
                setNeedsLayout()
            }
        }
    }

    // MARK: - Sizing
    /// X, in content coordinates, where a line's text starts: past the gutter and the text inset.
    var leadingLineSpacing: CGFloat {
        if gutterWidthService.reservesGutterSpace {
            return gutterWidthService.gutterWidth + textContainerInset.left
        } else {
            return textContainerInset.left
        }
    }
    /// Width of the gutter column, including the leading safe-area inset. This is the region the
    /// Metal canvas (see ``MetalCanvasGeometry``) must never paint over.
    var totalGutterWidth: CGFloat {
        safeAreaInsets.left + gutterWidthService.gutterWidth
    }
    /// X, in gutter coordinates, of the column the line numbers are right-aligned in. Both the
    /// real line-number views and the sticky lines' copies of them use this, so they cannot drift.
    var lineNumberColumnX: CGFloat {
        let decorationWidth = gutterWidthService.showGutterDecorations ? gutterWidthService.gutterDecorationColumnWidth : 0
        return safeAreaInsets.left + gutterWidthService.gutterLeadingPadding + decorationWidth
            + gutterWidthService.annotationColumnWidth
    }
    /// Width of the line-number column; the digits are right-aligned to its trailing edge.
    var lineNumberColumnWidth: CGFloat {
        gutterWidthService.lineNumberWidth
    }
    private var insetViewport: CGRect {
        let x = viewport.minX - textContainerInset.left
        let y = viewport.minY - textContainerInset.top
        let width = viewport.width + textContainerInset.left + textContainerInset.right
        let height = viewport.height + textContainerInset.top + textContainerInset.bottom
        return CGRect(x: x, y: y, width: width, height: height)
    }
    /// Extra vertical space, in points, laid out above and below the visible viewport during
    /// ``layoutLinesInViewport()``. Lines within this band get their line fragments and views
    /// prepared before they're actually visible, so fast scrolling doesn't show a moment of
    /// unlaid-out content at the leading edge. Set to 0 to lay out exactly the visible rect.
    var verticalLayoutPadding: CGFloat = 350
    /// `insetViewport` expanded by ``verticalLayoutPadding`` on the vertical axis. This is the
    /// rect actually used to decide which lines get laid out.
    private var paddedInsetViewport: CGRect {
        insetViewport.insetBy(dx: 0, dy: -verticalLayoutPadding)
    }
    /// `rect` is in content coordinates. The returned rect is the same band in line-local coordinates,
    /// so a line that starts above the viewport typesets the visible slice instead of everything
    /// from its first character down to the viewport bottom.
    private func lineLocalViewport(of lineYPosition: CGFloat, in rect: CGRect) -> CGRect {
        let localY = max(0, rect.minY - lineYPosition)
        let localMaxY = max(localY, rect.maxY - lineYPosition)
        return CGRect(x: 0, y: localY, width: max(rect.width, 0), height: localMaxY - localY)
    }
    /// UTF-16 range of the rows ``layoutLinesInViewport()`` lays out (``verticalLayoutPadding``
    /// included), or nil before there is a viewport. Selection chrome skips ranges outside it;
    /// it is recomputed on every layout pass, so scrolling brings them in.
    var laidOutCharacterRange: NSRange? {
        guard viewport.height > 0 else {
            return nil
        }
        let layoutBounds = paddedInsetViewport
        guard let firstRow = lineManager.row(containingYOffset: layoutBounds.minY),
              let lastRow = lineManager.row(containingYOffset: layoutBounds.maxY) else {
            return nil
        }
        let start = lineManager.location(ofRow: firstRow)
        let lastLine = lineManager.lineInfo(atRow: lastRow)
        return NSRange(location: start, length: lastLine.location + lastLine.totalLength - start)
    }
    private let contentSizeService: ContentSizeService
    private let gutterWidthService: GutterWidthService
    private let caretRectService: CaretRectService
    private let selectionRectService: SelectionRectService
    private let highlightService: HighlightService

    // MARK: - Rendering
    private let invisibleCharacterConfiguration: InvisibleCharacterConfiguration
    private let lineControllerStorage: LineControllerStorage
    private var needsLayout = false
    private var needsLayoutLineSelection = false

    init(lineManager: LineManager,
         languageMode: InternalLanguageMode,
         stringView: StringView,
         lineControllerStorage: LineControllerStorage,
         contentSizeService: ContentSizeService,
         gutterWidthService: GutterWidthService,
         caretRectService: CaretRectService,
         selectionRectService: SelectionRectService,
         highlightService: HighlightService,
         invisibleCharacterConfiguration: InvisibleCharacterConfiguration) {
        self.lineManager = lineManager
        lineManager.rowTopInsets = codeVisionStore
        self.languageMode = languageMode
        self.stringView = stringView
        self.invisibleCharacterConfiguration = invisibleCharacterConfiguration
        self.lineControllerStorage = lineControllerStorage
        self.contentSizeService = contentSizeService
        self.gutterWidthService = gutterWidthService
        self.caretRectService = caretRectService
        self.selectionRectService = selectionRectService
        self.highlightService = highlightService
        let cgPaintBackend = CGLinePaintBackend(linesContainerView: linesContainerView)
        self.cgPaintBackend = cgPaintBackend
        self.paintBackend = cgPaintBackend
        self.linesContainerView.isUserInteractionEnabled = false
        self.lineNumbersContainerView.isUserInteractionEnabled = false
        self.gutterContainerView.isUserInteractionEnabled = false
        self.gutterBackgroundView.isUserInteractionEnabled = false
        self.gutterSelectionBackgroundView.isUserInteractionEnabled = false
        self.lineSelectionBackgroundView.isUserInteractionEnabled = false
        self.foldRibbonView.lineManager = lineManager
        self.gutterDecorationView.lineManager = lineManager
        self.lineMarkerView.lineManager = lineManager
        self.gutterAnnotationView.lineManager = lineManager
        self.changeStripeView.lineManager = lineManager
        self.methodSeparatorView.lineManager = lineManager
        self.indentGuideView.lineManager = lineManager
        self.lineBackgroundView.lineManager = lineManager
        // Property default assignment skips didSet — paint chrome colors now so the
        // gutter never appears unstyled (or DefaultTheme near-black) on first layout.
        syncGutterBackgroundWithEditor()
        gutterBackgroundView.hairlineColor = theme.gutterHairlineColor
        gutterBackgroundView.hairlineWidth = theme.gutterHairlineWidth
        gutterSelectionBackgroundView.backgroundColor = theme.selectedLinesGutterBackgroundColor
        lineSelectionBackgroundView.backgroundColor = theme.selectedLineBackgroundColor
        syncMethodSeparatorHairline(
            color: pageGuideView?.hairlineColor,
            width: pageGuideView?.hairlineWidth ?? 0
        )
        applyFoldRibbonTheme()
        self.updateShownViews()
    }

    func redisplayVisibleLines() {
        // Dirty only — callers (and TextInputView.layoutSubviews) perform layout.
        setNeedsLayout()
        redisplayLines(withIDs: visibleLineIDs)
        setNeedsDisplayOnLines()
        setNeedsLayout()
    }

    /// Returns whether any visible edited line changed height. A same-height edit does not need
    /// another viewport layout; the line was just typeset and upserted here.
    @discardableResult
    /// `colorShiftLineID` names the line the shift applies to when several lines were edited (a split);
    /// without it the shift applies only to a single edited line. `colorShiftAttributes` are the
    /// attributes of a line that moved whole into the shifted line's place. A line in
    /// `seededLineIDs` was given the attributes of the text it now holds and is displayed as it is.
    func redisplayLines(withIDs lineIDs: Set<DocumentLineNodeID>,
                        colorShift: (utf16RangeInLine: NSRange, text: String)? = nil,
                        colorShiftLineID: DocumentLineNodeID? = nil,
                        colorShiftAttributes: NSAttributedString? = nil,
                        seededLineIDs: Set<DocumentLineNodeID> = [],
                        preservedEdit: (lineID: DocumentLineNodeID, location: Int)? = nil) -> Bool {
        recentlyEditedLineIDs.formUnion(lineIDs)
        let predictsATXHeadings = (languageMode as? TreeSitterInternalLanguageMode)?.predictsATXHeadings ?? false
        var heightChanged = false
        var preservedLineIDs: Set<DocumentLineNodeID> = []
        for lineID in lineIDs {
            if let lineController = lineControllerStorage[lineID] {
                let oldHeight = lineController.lineHeight
                let usedColorShift: Bool
                if let colorShift, lineIDs.count == 1 || colorShiftLineID == lineID {
                    usedColorShift = lineController.applyColorShift(
                        replacing: colorShift.utf16RangeInLine,
                        with: colorShift.text,
                        adopting: colorShiftAttributes,
                        predictsATXHeadings: predictsATXHeadings
                    )
                } else {
                    usedColorShift = false
                }
                var preserved = false
                if !usedColorShift && !seededLineIDs.contains(lineID) {
                    preserved = preservedEdit?.lineID == lineID
                        && lineController.noteEditAfterTypesetWindow(atLineLocalLocation: preservedEdit?.location ?? 0)
                    if !preserved {
                        lineController.invalidateEverything()
                    }
                }
                if preserved {
                    preservedLineIDs.insert(lineID)
                }
                // Only display the line if it's currently visible on the screen. Otherwise it's enough to invalidate it and redisplay it later.
                // A preserved edit is past the typeset window: the fragments on screen did not change.
                if visibleLineIDs.contains(lineID) {
                    if !preserved {
                        let lineYPosition = lineController.line.yPosition
                        let lineLocalViewport = lineLocalViewport(of: lineYPosition, in: paddedInsetViewport)
                        lineController.prepareToDisplayString(in: lineLocalViewport, syntaxHighlightAsynchronously: false)
                    }
                    let lineSize = CGSize(width: lineController.lineWidth, height: lineController.lineHeight)
                    contentSizeService.setSize(of: lineController.line, to: lineSize)
                    if abs(lineController.lineHeight - oldHeight) > .ulpOfOne {
                        heightChanged = true
                    }
                }
            }
        }
        let glyphLineIDs = lineIDs.subtracting(preservedLineIDs)
        if !glyphLineIDs.isEmpty {
            paintBackend.invalidateGlyphs(forLineIDs: glyphLineIDs)
            if isMetalRenderingActive, let metalCanvasView {
                metalCanvasView.withCoalescedPresent {
                    for lineID in glyphLineIDs where visibleLineIDs.contains(lineID) {
                        upsertLineFragmentsForDisplay(lineID: lineID)
                    }
                }
            }
        }
        return heightChanged
    }

    func clearRecentlyEditedLineIDs() {
        recentlyEditedLineIDs.removeAll()
    }

    /// Return at end-of-line does not change the edited line's glyphs. The new line also has no
    /// height until it is typeset, so following lines keep their old Y unless a full viewport
    /// layout runs now — waiting for a deferred pass is what left Metal presenting the pre-Return
    /// frame.
    func relayoutVisibleFragmentsAfterLineStructureChange() {
        paintBackend.invalidateForLineStructureChange()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Re-upsert Metal paint specs after async syntax highlighting refreshed `CTLine` colours.
    ///
    /// Each visible line's highlight completes independently (a separate `Task { @MainActor }`
    /// hop per line, per `LineController`), so this can be called several times in the same
    /// run-loop turn when one parse round finishes N visible lines at once. Deliberately does
    /// *not* call `presentMetalCanvasIfNeeded()` here — `upsertFragment` already calls
    /// `canvasView?.setNeedsDisplay()`, which schedules one deferred, coalesced present per
    /// run-loop turn (`MetalTextCanvasView.scheduleDeferredPresentIfNeeded`). Presenting
    /// synchronously per call would turn that into N separate encode + `waitUntilScheduled`
    /// cycles instead of one.
    func refreshMetalGlyphsAfterSyntaxHighlight(for lineID: DocumentLineNodeID) {
        guard isMetalRenderingActive, visibleLineIDs.contains(lineID) else {
            return
        }
        upsertLineFragmentsForDisplay(lineID: lineID)
    }

    func invalidateSyntaxHighlightingOnVisibleLines() {
        for lineID in visibleLineIDs {
            lineControllerStorage[lineID]?.invalidateSyntaxColorsOnly()
        }
    }

    /// Rows of visible lines whose colours are still the keystroke's shifted guess.
    func visibleStaleColorRows() -> Set<Int> {
        var rows = Set<Int>()
        for lineID in visibleLineIDs {
            if let lineController = lineControllerStorage[lineID], lineController.colorsStale {
                rows.insert(lineController.line.index)
            }
        }
        return rows
    }

    func invalidateSyntaxColors(onRows rows: Set<Int>, lineManager: LineManager) {
        guard !rows.isEmpty, lineManager.lineCount > 0 else {
            return
        }
        let lastRow = lineManager.lineCount - 1
        for row in rows {
            guard row >= 0, row <= lastRow else {
                continue
            }
            let line = lineManager.line(atRow: row)
            lineControllerStorage[line.id]?.invalidateSyntaxColorsOnly()
        }
    }

    /// Appearance change: glyph instance colors were baked at extract time. Drop cache keys so
    /// the next layout re-extracts against the new `effectiveAppearance`.
    func invalidateMetalGlyphsForAppearanceChange() {
        guard isMetalRenderingActive else {
            return
        }
        paintBackend.invalidateGlyphs(forLineIDs: visibleLineIDs)
        paintBackend.setNeedsDisplay()
    }

    func setNeedsDisplayOnLines() {
        for lineController in lineControllerStorage {
            lineController.setNeedsDisplayOnLineFragmentViews()
        }
        // Display-only invalidation (invisible-character toggles, marked-text changes) does not run
        // `layoutLinesInViewport`. The CG path just re-`draw`s the fragment views; the Metal path
        // has no views, so re-upsert a fresh spec per visible fragment (glyph extract is skipped
        // when neither the `CTLine` identity nor the cull rect changed).
        upsertVisibleFragmentsForDisplayInvalidation()
        paintBackend.setNeedsDisplay()
    }

    /// Glyph instance colors Metal currently holds for `lineID` (or every fragment when `nil`),
    /// empty when Metal is not active. Debug/test only.
    func metalDebugGlyphColors(forLineID lineID: DocumentLineNodeID? = nil) -> [SIMD4<Float>] {
        guard isMetalRenderingActive else {
            return []
        }
        return metalRenderer?.debugGlyphColors(forLineID: lineID) ?? []
    }

    func metalDebugGlyphOrigins(forLineID lineID: DocumentLineNodeID? = nil) -> [SIMD2<Float>] {
        guard isMetalRenderingActive else {
            return []
        }
        return metalRenderer?.debugGlyphOrigins(forLineID: lineID) ?? []
    }

    /// Debug/PerfHarness snapshot of the Metal backend, or `nil` when Metal is not active.
    var metalDebugStats: MetalRenderer.DebugStats? {
        isMetalRenderingActive ? metalRenderer?.debugStats : nil
    }

    var metalPaintGeneration: UInt64 {
        metalRenderer?.paintGeneration ?? 0
    }

    var metalAtlasCensus: (nonzero: Int, total: Int, pages: Int)? {
        guard isMetalRenderingActive else {
            return nil
        }
        return metalRenderer?.atlasCensus()
    }

    /// Swap the paint backend between the CG reuse-queue and the Metal renderer. Returns `true` when
    /// the requested state is in effect afterwards (a `true` request needs a Metal device + canvas).
    @discardableResult
    func setMetalRenderingActive(_ active: Bool) -> Bool {
        if active {
            guard let metalCanvasView else {
                return false
            }
            if metalRenderer == nil {
                metalRenderer = MetalRenderer(canvasView: metalCanvasView)
                metalRenderer?.onAtlasWarmed = { [weak self] in
                    self?.setNeedsLayout()
                    self?.textInputView?.setNeedsLayout()
                    (self?.textInputView as? TextInputView)?.scheduleDeferredLayoutIfNeeded()
                }
            }
            guard let metalRenderer else {
                return false
            }
            guard !isMetalRenderingActive else {
                return true
            }
            cgPaintBackend.removeFragments(ids: cgPaintBackend.trackedFragmentIDs)
            paintBackend = metalRenderer
            isMetalRenderingActive = true
            metalRenderer.prewarm(font: theme.font as CTFont, scale: metalCanvasView.effectiveBackingScale)
        } else {
            guard isMetalRenderingActive else {
                return true
            }
            metalRenderer.map { $0.removeFragments(ids: $0.trackedFragmentIDs) }
            paintBackend = cgPaintBackend
            isMetalRenderingActive = false
        }
        setupViewHierarchy()
        updateShownViews()
        setNeedsLayout()
        return active == isMetalRenderingActive
    }

    /// Copies the right-margin hairline onto method separators. `color == nil` or `width <= 0`
    /// falls back to the theme's page-guide stroke at ``pageGuideHairlineOpacity``.
    func syncMethodSeparatorHairline(color: NSColor?, width: CGFloat) {
        methodSeparatorView.separatorColor = color
            ?? theme.pageGuideHairlineColor.withAlphaComponent(pageGuideHairlineOpacity)
        methodSeparatorView.separatorWidth = width > 0 ? width : theme.pageGuideHairlineWidth
    }

    func textPreview(containing needleRange: NSRange, peekLength: Int = 50) -> TextPreview? {
        let lines = lineManager.lines(in: needleRange)
        guard !lines.isEmpty else {
            return nil
        }
        let firstLine = lines[0]
        let lastLine = lines[lines.count - 1]
        let minimumLocation = firstLine.location
        let maximumLocation = lastLine.location + lastLine.data.length
        let startLocation = max(needleRange.location - peekLength, minimumLocation)
        let endLocation = min(NSMaxRange(needleRange) + peekLength, maximumLocation)
        let previewLength = endLocation - startLocation
        let previewRange = NSRange(location: startLocation, length: previewLength)
        let lineControllers = lines.map { lineControllerStorage.getOrCreateLineController(for: $0) }
        let localNeedleLocation = needleRange.location - startLocation
        let localNeedleLength = min(needleRange.length, previewRange.length)
        let needleInPreviewRange = NSRange(location: localNeedleLocation, length: localNeedleLength)
        return TextPreview(needleRange: needleRange,
                           previewRange: previewRange,
                           needleInPreviewRange: needleInPreviewRange,
                           lineControllers: lineControllers)
    }
}

// MARK: - EditorTextInput
extension LayoutManager {
    func firstRect(for range: NSRange) -> CGRect {
        let location = min(max(range.location, 0), stringView.length)
        guard let line = lineManager.line(containingCharacterAt: location) else {
            return .zero
        }
        let lineController = lineControllerStorage.getOrCreateLineController(for: line)
        let localRange = NSRange(location: location - line.location, length: min(max(range.length, 0), line.value))
        let lineContentsRect = lineController.firstRect(for: localRange)
        let visibleWidth = viewport.width - gutterWidthService.gutterWidth
        let xPosition = lineContentsRect.minX + textContainerInset.left + gutterWidthService.gutterWidth
        let yPosition = line.yPosition + lineContentsRect.minY + textContainerInset.top
        let width = min(lineContentsRect.width, visibleWidth)
        return CGRect(x: xPosition, y: yPosition, width: width, height: lineContentsRect.height)
    }

    func closestIndex(to point: CGPoint) -> Int? {
        let adjustedXPosition = point.x - leadingLineSpacing
        let adjustedYPosition = point.y - textContainerInset.top
        let adjustedPoint = CGPoint(x: adjustedXPosition, y: adjustedYPosition)
        if let line = lineManager.line(containingYOffset: adjustedPoint.y) {
            return closestIndex(to: adjustedPoint, in: typesetLineController(for: line))
        } else if adjustedPoint.y <= 0 {
            return closestIndex(to: adjustedPoint, in: typesetLineController(for: lineManager.firstLine))
        } else {
            let lastLine = lineManager.lastLine
            if adjustedPoint.y >= lastLine.yPosition {
                return closestIndex(to: adjustedPoint, in: typesetLineController(for: lastLine))
            } else {
                return stringView.length
            }
        }
    }

    func inlayHintAnchor(at point: CGPoint) -> Int? {
        let y = point.y - textContainerInset.top
        guard let line = lineManager.line(containingYOffset: y) else { return nil }
        let local = CGPoint(x: point.x - leadingLineSpacing, y: y - line.yPosition)
        return typesetLineController(for: line).inlayHintAnchor(at: local)
    }

    /// The chip under `point` and the offset in its label the point is over (see ``LineController/inlayLabelHit(at:)``).
    func inlayLabelHit(at point: CGPoint) -> (anchor: Int, labelOffset: Int)? {
        let y = point.y - textContainerInset.top
        guard let line = lineManager.line(containingYOffset: y) else { return nil }
        let local = CGPoint(x: point.x - leadingLineSpacing, y: y - line.yPosition)
        return typesetLineController(for: line).inlayLabelHit(at: local)
    }

    func foldPlaceholderHitTest(at point: CGPoint) -> (CGRect, FoldRegion)? {
        guard let foldingModel, foldingModel.isEnabled else {
            return nil
        }
        let adjustedY = point.y - textContainerInset.top
        guard let line = lineManager.line(containingYOffset: adjustedY),
              let region = foldingModel.collapsedFold(withHeaderLineID: line.id),
              region.isCollapsed else {
            return nil
        }
        let lineController = typesetLineController(for: line)
        guard let localRect = lineController.foldPlaceholderRect() else {
            return nil
        }
        let viewRect = CGRect(
            x: localRect.minX + leadingLineSpacing + textContainerInset.left + gutterWidthService.gutterWidth,
            y: localRect.minY + line.yPosition + textContainerInset.top,
            width: localRect.width,
            height: localRect.height
        )
        guard viewRect.contains(point) else {
            return nil
        }
        return (viewRect, region)
    }

    /// The controller for `line`, typeset in full. Controllers far from the viewport are evicted
    /// (`evictDistantLineControllers`) and lines outside the laid-out band were never typeset, so
    /// a point or caret on such a line (keyboard movement from an off-screen caret) lays it out
    /// here instead of falling back to the document's start or end.
    private func typesetLineController(for line: DocumentLineNode) -> LineController {
        let lineController = lineControllerStorage.getOrCreateLineController(for: line)
        // A new controller reports finished typesetting with no fragments until it's prepared.
        if lineController.numberOfLineFragments == 0 || !lineController.isFinishedTypesetting {
            lineController.constrainingWidth = constrainingLineWidth
            lineController.prepareToDisplayString(toLocation: line.data.totalLength, syntaxHighlightAsynchronously: true)
        }
        return lineController
    }

    private func closestIndex(to point: CGPoint, in lineController: LineController) -> Int {
        let line = lineController.line
        let localPoint = CGPoint(x: point.x, y: point.y - line.yPosition)
        return lineController.closestIndex(to: localPoint)
    }
}

// MARK: - Block Selection
extension LayoutManager {
    /// Row index of the document line at `yPosition` (view-space). Falls back to the first/last
    /// line when `yPosition` falls outside the laid-out content, mirroring `closestIndex(to:)`'s
    /// own y-fallback branches. Used to seed and extend a block/column selection from a mouse point.
    func lineIndex(forYPosition yPosition: CGFloat) -> Int {
        let adjustedYPosition = yPosition - textContainerInset.top
        if let line = lineManager.line(containingYOffset: adjustedYPosition) {
            return line.index
        } else if adjustedYPosition <= 0 {
            return lineManager.firstLine.index
        } else {
            return lineManager.lastLine.index
        }
    }

    /// Character index closest to `xPosition` (view-space) within the first visual line fragment
    /// of the document line at `row`, clamped to that line's own bounds (excluding its line
    /// delimiter). Used by column/block selection, which reasons about specific document rows
    /// rather than a y-position — rows may be off-screen, so this typesets the line on demand via
    /// `prepareLineForDisplay(atLocation:)` rather than relying on it already being laid out.
    func closestIndex(toXPosition xPosition: CGFloat, inLineAtRow row: Int) -> Int {
        let line = lineManager.line(atRow: row)
        prepareLineForDisplay(atLocation: line.location)
        guard let lineController = lineControllerStorage[line.id] else {
            return line.location
        }
        let adjustedXPosition = xPosition - leadingLineSpacing
        let globalIndex = lineController.closestIndex(to: CGPoint(x: adjustedXPosition, y: 0))
        return min(max(globalIndex, line.location), line.location + line.data.length)
    }
}

// MARK: - Layout
extension LayoutManager {
    func setNeedsLayout() {
        needsLayout = true
    }

    func layoutIfNeeded() {
        if needsLayout {
            PenumbraSignposts.event("LayoutManager.layoutStarted")
            needsLayout = false
            codeFoldingManager?.updateIfNeeded()
            let performLayout = { [self] in
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layoutGutter()
                layoutLineSelection()
                layoutLinesInViewport()
                updateLineNumberColors()
                CATransaction.commit()
            }
            if isMetalRenderingActive, let metalCanvasView {
                // Coalesce every `setNeedsDisplay` this pass triggers (`setViewport`, each
                // `upsertFragment`) into the single present below, run *after* the disableActions
                // transaction. `presentsWithTransaction` commits the drawable at
                // `CATransaction.commit`; disableActions swallows that contents update, which is
                // the blank-editor symptom (offscreen encode still has glyphs, the on-screen
                // `CAMetalLayer` stays clear).
                // A scroll must land in the same frame as the gutter's line numbers. A resize must
                // too: the canvas takes its new bounds in this frame, and until a drawable of the
                // new size is presented Core Animation stretches the old one over them, so every
                // tick of a panel drag that only changes the editor's size squashed the text.
                let viewportChanged = viewport != lastPresentedViewport
                lastPresentedViewport = viewport
                metalCanvasView.withCoalescedPresent(immediately: viewportChanged, performLayout)
            } else {
                performLayout()
            }
            scheduleMetalRasterRetryIfNeeded()
            PenumbraSignposts.event("LayoutManager.layoutCompleted")
        }
    }

    /// A layout pass that hit the per-frame glyph raster cap left some visible glyphs un-extracted;
    /// re-drive layout (bounded) so they fill in over the next few passes. Bounded so a viewport
    /// that is genuinely all-cold doesn't spin — the rest fills in on the next real scroll.
    private func scheduleMetalRasterRetryIfNeeded() {
        guard isMetalRenderingActive, metalRenderer?.consumePendingRasterRetry() == true else {
            metalRasterRetryCount = 0
            return
        }
        guard metalRasterRetryCount < Self.maxMetalRasterRetries else {
            return
        }
        metalRasterRetryCount += 1
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            self.setNeedsLayout()
            self.textInputView?.setNeedsLayout()
        }
    }

    func setNeedsLayoutLineSelection() {
        needsLayoutLineSelection = true
    }

    var lineBackgrounds: [LineBackground] {
        get { lineBackgroundView.store.bands }
        set {
            guard !(newValue.isEmpty && lineBackgroundView.store.isEmpty) else { return }
            lineBackgroundView.store.replace(with: newValue)
            lineBackgroundsDidChange()
        }
    }

    var hasLineBackgrounds: Bool {
        !lineBackgroundView.store.isEmpty
    }

    /// Moves the line backgrounds through an edit; see ``LineBackgroundStore/applyEdit(_:)``.
    func applyLineBackgroundEdit(_ edit: GutterLineMarkerEdit) {
        if lineBackgroundView.store.applyEdit(edit) {
            lineBackgroundsDidChange()
        }
    }

    var lineBackgroundFillsForTesting: [LineBackgroundFill] {
        lineBackgroundView.fills(clip: lineBackgroundView.bounds)
    }

    private func lineBackgroundsDidChange() {
        lineBackgroundView.needsDisplay = true
        lineBackgroundView.isHidden = lineBackgroundView.store.isEmpty || isMetalRenderingActive
        setNeedsLayout()
        textInputView?.setNeedsLayout()
        guard isMetalRenderingActive else {
            return
        }
        updateMetalCanvasPaintSpec()
        presentMetalCanvasIfNeeded()
    }

    /// Publish the row set the method-separator overlay should draw.
    func setMethodSeparatorRows(_ rows: [Int]) {
        guard rows != methodSeparatorView.separatorRows else {
            return
        }
        methodSeparatorView.separatorRows = rows
        guard isMetalRenderingActive else {
            return
        }
        updateMetalCanvasPaintSpec()
        presentMetalCanvasIfNeeded()
    }

    func layoutLineSelectionIfNeeded() {
        if needsLayoutLineSelection {
            needsLayoutLineSelection = false
            CATransaction.begin()
            CATransaction.setDisableActions(false)
            layoutLineSelection()
            updateLineNumberColors()
            CATransaction.commit()
            updateMetalCanvasPaintSpec()
            presentMetalCanvasIfNeeded()
        }
    }

    private func layoutGutter() {
        syncGutterBackgroundWithEditor()
        let contentSize = contentSizeService.contentSize
        gutterContainerView.frame = CGRect(x: viewport.minX, y: 0, width: totalGutterWidth, height: contentSize.height)
        gutterBackgroundView.frame = CGRect(x: 0, y: viewport.minY, width: totalGutterWidth, height: viewport.height)
        lineNumbersContainerView.frame = CGRect(x: 0, y: 0, width: totalGutterWidth, height: contentSize.height)
        let decorationWidth = gutterWidthService.showGutterDecorations ? gutterWidthService.gutterDecorationColumnWidth : 0
        if gutterWidthService.showGutterDecorations {
            gutterDecorationView.frame = CGRect(x: 0, y: 0, width: decorationWidth, height: contentSize.height)
            gutterDecorationView.textContainerInsetTop = textContainerInset.top
        }
        var interactive: CGRect?
        let annotationWidth = gutterWidthService.annotationColumnWidth
        if annotationWidth > 0 {
            // Only the visible part of the column, like the line markers.
            let annotationFrame = CGRect(x: safeAreaInsets.left + decorationWidth, y: viewport.minY,
                                         width: annotationWidth, height: viewport.height)
            if gutterAnnotationView.frame != annotationFrame || gutterAnnotationContentHeight != contentSize.height {
                gutterAnnotationView.frame = annotationFrame
                gutterAnnotationContentHeight = contentSize.height
                gutterAnnotationView.needsDisplay = true
            }
            gutterAnnotationView.textContainerInsetTop = textContainerInset.top
            gutterAnnotationView.rowHeight = theme.font.lineHeight * lineHeightMultiplier
            interactive = annotationFrame
        }
        let stripeWidth = gutterWidthService.changeStripeWidth
        if stripeWidth > 0 {
            let numbersWidth = gutterWidthService.showLineNumbers ? gutterWidthService.lineNumberWidth : 0
            let leading = gutterWidthService.showLineNumbers ? gutterWidthService.gutterLeadingPadding : 0
            let stripeX = safeAreaInsets.left + leading + decorationWidth + annotationWidth + numbersWidth
            let stripeFrame = CGRect(x: stripeX, y: viewport.minY, width: stripeWidth, height: viewport.height)
            if changeStripeView.frame != stripeFrame {
                changeStripeView.frame = stripeFrame
                changeStripeView.needsDisplay = true
            }
            changeStripeView.textContainerInsetTop = textContainerInset.top
            interactive = interactive.map { $0.union(stripeFrame) } ?? stripeFrame
        }
        let markerWidth = gutterWidthService.lineMarkerColumnWidth
        if markerWidth > 0 {
            let ribbonWidth = showFoldingRibbon ? gutterWidthService.foldingRibbonWidth : 0
            // Only the visible part of the column: a redraw (scrolling, edits, folding) then
            // paints the visible rows, never the whole document's.
            let markerFrame = CGRect(x: totalGutterWidth - ribbonWidth - markerWidth, y: viewport.minY,
                                     width: markerWidth, height: viewport.height)
            // Folding, wrapping and added lines change the content height and move rows.
            if lineMarkerView.frame != markerFrame || lineMarkerContentHeight != contentSize.height {
                lineMarkerView.frame = markerFrame
                lineMarkerContentHeight = contentSize.height
                lineMarkerView.needsDisplay = true
            }
            lineMarkerView.textContainerInsetTop = textContainerInset.top
            lineMarkerView.rowHeight = theme.font.lineHeight * lineHeightMultiplier
            interactive = interactive.map { $0.union(markerFrame) } ?? markerFrame
        }
        if showFoldingRibbon {
            let ribbonWidth = gutterWidthService.foldingRibbonWidth
            let ribbonFrame = CGRect(x: totalGutterWidth - ribbonWidth, y: 0, width: ribbonWidth, height: contentSize.height)
            foldRibbonView.frame = ribbonFrame
            foldRibbonView.textContainerInsetTop = textContainerInset.top
            foldRibbonView.rowHeight = theme.font.lineHeight * lineHeightMultiplier
            interactive = interactive.map { $0.union(ribbonFrame) } ?? ribbonFrame
        }
        if gutterWidthService.showGutterDecorations {
            let decorationFrame = CGRect(x: 0, y: 0, width: decorationWidth, height: contentSize.height)
            interactive = interactive.map { $0.union(decorationFrame) } ?? decorationFrame
        }
        gutterContainerView.interactiveRect = interactive
    }

    private func layoutLineSelection() {
        if let rect = getLineSelectionRect() {
            gutterSelectionBackgroundView.frame = CGRect(x: 0, y: rect.minY, width: totalGutterWidth, height: rect.height)
            let lineSelectionBackgroundOrigin = CGPoint(x: viewport.minX + totalGutterWidth, y: rect.minY)
            let lineSelectionBackgroundSize = CGSize(width: scrollViewWidth - gutterWidthService.gutterWidth, height: rect.height)
            lineSelectionBackgroundView.frame = CGRect(origin: lineSelectionBackgroundOrigin, size: lineSelectionBackgroundSize)
        }
    }

    var lineSelectionRectForTesting: CGRect? { getLineSelectionRect() }

    private func getLineSelectionRect() -> CGRect? {
        guard lineSelectionDisplayType.shouldShowLineSelection, var selectedRange = selectedRange else {
            return nil
        }
        guard let (startLine, endLine) = lineManager.startAndEndLine(in: selectedRange) else {
            return nil
        }
        // If the line starts where our selection ends then our selection end son a line break and we will not include the following line.
        var realEndLine = endLine
        if selectedRange.upperBound == endLine.location && startLine !== endLine {
            realEndLine = endLine.previous
            selectedRange = NSRange(location: selectedRange.lowerBound, length: max(selectedRange.length - 1, 0))
        }
        switch lineSelectionDisplayType {
        case .line:
            // The room of a lens above the first line is not part of the line that is selected.
            let minY = startLine.yPosition + lineManager.textTopInset(ofRow: startLine.index)
            let height = (realEndLine.yPosition + realEndLine.data.lineHeight) - minY
            return CGRect(x: 0, y: textContainerInset.top + minY, width: scrollViewWidth, height: height)
        case .lineFragment:
            let startCaretRect = caretRectService.caretRect(at: selectedRange.lowerBound, allowMovingCaretToNextLineFragment: false)
            let endCaretRect = caretRectService.caretRect(at: selectedRange.upperBound, allowMovingCaretToNextLineFragment: false)
            let startLineFragmentHeight = startCaretRect.height * lineHeightMultiplier
            let endLineFragmentHeight = endCaretRect.height * lineHeightMultiplier
            let minY = startCaretRect.minY - (startLineFragmentHeight - startCaretRect.height) / 2
            let maxY = endCaretRect.maxY + (endLineFragmentHeight - endCaretRect.height) / 2
            return CGRect(x: 0, y: minY, width: scrollViewWidth, height: maxY - minY)
        case .disabled:
            return nil
        }
    }

    /// Typesets only the line containing `location`, without walking every line before it.
    ///
    /// The target line's Y position (`line.yPosition`) is read from the line manager's red-black
    /// tree in O(log n) using each earlier line's currently-known height — which is exact for
    /// lines that have already been laid out, but an estimate for ones that haven't. So a jump to
    /// a distant, never-visited location may land at a slightly imprecise Y offset if earlier
    /// lines wrap differently than estimated; this self-corrects the same way ordinary scrolling
    /// already does, as those lines are eventually measured. This trade-off is what makes
    /// jump-to-location navigation on a large document O(log n) instead of O(location).
    func prepareLineForDisplay(atLocation location: Int) {
        let safeLocation = min(max(location, 0), stringView.length)
        guard let line = lineManager.line(containingCharacterAt: safeLocation) else {
            return
        }
        let lineLocalLocation = min(safeLocation, line.location + line.data.length) - line.location
        let lineController = lineControllerStorage.getOrCreateLineController(for: line)
        lineController.constrainingWidth = constrainingLineWidth
        lineController.prepareToDisplayString(toLocation: lineLocalLocation, syntaxHighlightAsynchronously: true)
        let lineSize = CGSize(width: lineController.lineWidth, height: lineController.lineHeight)
        contentSizeService.setSize(of: lineController.line, to: lineSize)
    }

    /// Vertical center of the visual line fragment containing `location`, in content coordinates.
    func lineAnchorY(at location: Int) -> CGFloat? {
        let safeLocation = min(max(location, 0), stringView.length)
        guard let line = lineManager.line(containingCharacterAt: safeLocation) else {
            return nil
        }
        prepareLineForDisplay(atLocation: safeLocation)
        let lineController = lineControllerStorage.getOrCreateLineController(for: line)
        let lineLocalLocation = min(max(safeLocation - line.location, 0), line.data.length)
        if let fragment = lineController.lineFragmentNode(containingCharacterAt: lineLocalLocation)?.data.lineFragment {
            return textContainerInset.top + line.yPosition + fragment.yPosition + fragment.scaledSize.height / 2
        }
        let lineTop = textContainerInset.top + line.yPosition
        return TypewriterScrollingPolicy.anchorY(lineYPosition: lineTop, lineHeight: lineController.lineHeight)
    }

    // swiftlint:disable:next function_body_length
    private func layoutLinesInViewport() {
        let signpost = PenumbraSignposts.performance.beginInterval("LayoutManager.layoutLinesInViewport")
        defer { PenumbraSignposts.performance.endInterval("LayoutManager.layoutLinesInViewport", signpost) }
        // Immediately bail out from generating lines in a viewport of zero size.
        guard viewport.size.width > 0 && viewport.size.height > 0 else {
            return
        }
        // Position the Metal canvas and hand the backend the current cull rect *before* any
        // `upsertFragment`, so this pass's glyph extract uses the up-to-date `emitRect`.
        layoutMetalCanvas()
        let oldVisibleLineIDs = visibleLineIDs
        let oldVisibleLineFragmentIDs = paintBackend.trackedFragmentIDs
        // Layout lines within a padded band around the viewport, so lines about to scroll into
        // view already have their fragments and views prepared (see verticalLayoutPadding).
        let layoutBounds = paddedInsetViewport
        var nextLine = lineManager.line(containingYOffset: layoutBounds.minY)
        var laidOutRows: ClosedRange<Int>?
        if let startLine = nextLine {
            let endLine = lineManager.line(containingYOffset: layoutBounds.maxY) ?? lineManager.lastLine
            laidOutRows = startLine.index ... max(startLine.index, endLine.index)
            let start = startLine.location
            let end = endLine.location + endLine.data.totalLength
            stringView.prefetch(utf16Range: NSRange(location: start, length: max(0, end - start)))
        }
        var appearedLineIDs: Set<DocumentLineNodeID> = []
        var appearedLineFragmentIDs: Set<LineFragmentID> = []
        var maxY = layoutBounds.minY
        var contentOffsetAdjustmentY: CGFloat = 0
        // A character on one line must not re-extract every other visible line. A line may skip
        // its upsert only when nothing its paint spec depends on moved: its Y, the cull rect
        // (scrolling), highlighted ranges, focus dimming, and marked text.
        let focusDimmed = (focusModeController?.effectiveUnfocusedAlpha ?? 1) < 0.999
        let hasHighlightedRanges = !highlightService.highlightedRanges.isEmpty
        while let line = nextLine, maxY < layoutBounds.maxY, constrainingLineWidth > 0 {
            // A folded-away line contributes zero height and no views; skip it entirely rather
            // than typesetting it, and move on to the next row without advancing maxY. (The
            // *starting* line for this walk already skips hidden lines for free, since
            // `line(containingYOffset:)` can never land inside a zero-height range — but this
            // walk advances row-by-row from there, so hidden lines in the middle of the visible
            // range need this explicit check.)
            if let foldingModel, foldingModel.isLineHidden(line.id) {
                nextLine = line.index < lineManager.lineCount - 1 ? lineManager.line(atRow: line.index + 1) : nil
                continue
            }
            appearedLineIDs.insert(line.id)
            // A row lookup in `PackedLineIndex` is a tree walk plus a leaf-slot sum; it was ~10%
            // of main-thread time when read several times per line. Y only depends on rows above.
            let lineYPosition = line.yPosition
            let lineLocation = line.location
            let lineController = lineControllerStorage.getOrCreateLineController(for: line)
            let nextInlayHints = inlayHints(forLineAt: lineLocation, length: line.data.length)
            let nextTopInset = codeVisionStore.isEmpty ? 0 : codeVisionStore.inset(forRow: line.index)
            let widthUnchanged = abs(lineController.constrainingWidth - constrainingLineWidth) < 0.5
            let fragmentIDs = lineController.lineFragmentIDs
            let fragmentsAlreadyPainted = !fragmentIDs.isEmpty
                && fragmentIDs.allSatisfy { oldVisibleLineFragmentIDs.contains($0) }
            let lineLocalViewport = lineLocalViewport(of: lineYPosition, in: CGRect(x: 0, y: maxY, width: layoutBounds.width, height: layoutBounds.maxY - maxY))
            if lineController.isSyntaxHighlightPending {
                lineController.retryPendingSyntaxHighlight()
            }
            if !focusDimmed,
               !hasHighlightedRanges,
               markedRange == nil,
               widthUnchanged,
               oldVisibleLineIDs.contains(line.id),
               !recentlyEditedLineIDs.contains(line.id),
               lineController.lastLaidOutYPosition == lineYPosition,
               lineController.isPaintStable,
               fragmentsAlreadyPainted,
               lineController.inlayHints == nextInlayHints,
               lineController.topInset == nextTopInset,
               lineController.isDisplayWidthCurrent(viewportWidth: layoutBounds.width),
               lineController.typesetWindowCovers(lineLocalViewport),
               paintBackend.isPaintCurrent(for: fragmentIDs) {
                appearedLineFragmentIDs.formUnion(fragmentIDs)
                // The label is cheap and its number changes when a line above is inserted.
                layoutLineNumberView(for: line, lineYPosition: lineYPosition)
                maxY = max(maxY, textContainerInset.top + lineYPosition + lineController.lineHeight)
                if line.index < lineManager.lineCount - 1 && maxY < layoutBounds.maxY {
                    nextLine = lineManager.line(atRow: line.index + 1)
                } else {
                    nextLine = nil
                }
                continue
            }
            // Prepare to line controller to display text.
            let oldLineHeight = lineController.lineHeight
            lineController.constrainingWidth = constrainingLineWidth
            // Set before the line is prepared: a change re-typesets it with the hints' room.
            lineController.inlayHints = nextInlayHints
            lineController.topInset = nextTopInset
            let highlightAsynchronously = !recentlyEditedLineIDs.contains(line.id)
            lineController.prepareToDisplayString(in: lineLocalViewport, syntaxHighlightAsynchronously: highlightAsynchronously)
            layoutLineNumberView(for: line, lineYPosition: lineYPosition)
            // Layout line fragments ("sublines") in the line until we have filled the viewport.
            let lineFragmentControllers = lineController.lineFragmentControllers(in: layoutBounds, lineYPosition: lineYPosition)
            let collapsedFold = foldingModel?.collapsedFold(withHeaderLineID: line.id)
            let lineRange = NSRange(location: lineLocation, length: line.data.length)
            let focusedLineRanges = focusModeController?.focusedRanges(forLineWithID: line.id, lineRange: lineRange) ?? []
            // Apply marked text before upsert so `LineFragmentPaintSpec.decorations` is current.
            if let markedRange = markedRange {
                let markedLineRange = NSRange(location: lineController.line.location, length: lineController.line.data.totalLength)
                let localMarkedRange = markedRange.local(to: markedLineRange)
                lineController.setMarkedTextOnLineFragments(localMarkedRange)
            } else {
                lineController.setMarkedTextOnLineFragments(nil)
            }
            for (lineFragmentIndex, lineFragmentController) in lineFragmentControllers.enumerated() {
                let lineFragment = lineFragmentController.lineFragment
                var lineFragmentFrame: CGRect = .zero
                appearedLineFragmentIDs.insert(lineFragment.id)
                lineFragmentController.highlightedRangeFragments = highlightService.highlightedRangeFragments(for: lineFragment,
                                                                                                              inLineWithID: line.id)
                lineFragmentController.unfocusedAlpha = focusModeController?.effectiveUnfocusedAlpha ?? 1
                lineFragmentController.focusedRanges = focusedLineRanges.compactMap { range in
                    range.overlaps(lineFragment.range) ? range.capped(to: lineFragment.range) : nil
                }
                lineFragmentController.foldPlaceholderText = (collapsedFold != nil && lineFragmentIndex == lineFragmentControllers.count - 1)
                    ? collapsedFold?.placeholder
                    : nil
                lineFragmentController.inlayHints = lineController.inlayHints.filter { hint in
                    hint.localOffset > lineFragment.range.location && hint.localOffset <= lineFragment.range.upperBound
                        || hint.localOffset == 0 && lineFragment.index == 0
                }
                layoutLineFragmentView(
                    for: lineFragmentController,
                    lineID: line.id,
                    lineLocation: lineLocation,
                    lineYPosition: lineYPosition,
                    isLastLineFragment: lineFragmentIndex == lineFragmentControllers.count - 1,
                    lineEndsWithLineBreak: line.data.delimiterLength > 0,
                    lineFragmentFrame: &lineFragmentFrame
                )
                maxY = lineFragmentFrame.maxY
            }
            if lineFragmentControllers.isEmpty {
                // An empty line (Return at end-of-line) has no fragment controllers, but it still
                // occupies estimated line height. Advance maxY so the viewport walk continues;
                // stopping here used to treat every following line as scrolled-out and Metal
                // dropped their glyphs until a resize.
                maxY = max(maxY, textContainerInset.top + lineYPosition + lineController.lineHeight)
            }
            let lineSize = CGSize(width: lineController.lineWidth, height: lineController.lineHeight)
            contentSizeService.setSize(of: lineController.line, to: lineSize)
            lineController.lastLaidOutYPosition = lineYPosition
            let isSizingLineAboveTopEdge = lineYPosition < insetViewport.minY + textContainerInset.top
            if isSizingLineAboveTopEdge && lineController.isFinishedTypesetting {
                contentOffsetAdjustmentY += lineController.lineHeight - oldLineHeight
            }
            if line.index < lineManager.lineCount - 1 && maxY < layoutBounds.maxY {
                nextLine = lineManager.line(atRow: line.index + 1)
            } else {
                nextLine = nil
            }
        }
        let contentSize = contentSizeService.contentSize
        linesContainerView.frame = CGRect(x: 0, y: 0, width: contentSize.width, height: contentSize.height)
        if !lineBackgroundView.store.isEmpty {
            lineBackgroundView.textContainerInsetTop = textContainerInset.top
            lineBackgroundView.frame = CGRect(x: 0, y: 0, width: max(contentSize.width, scrollViewWidth), height: contentSize.height)
        }
        if showIndentGuides {
            if indentGuideView.stringView !== stringView { indentGuideView.stringView = stringView }
            indentGuideView.textContainerInsetTop = textContainerInset.top
            indentGuideView.originX = leadingLineSpacing
            indentGuideView.frame = CGRect(x: 0, y: 0, width: max(contentSize.width, scrollViewWidth), height: contentSize.height)
        }
        if showMethodSeparators {
            let separatorWidth = max(contentSize.width, scrollViewWidth)
            methodSeparatorView.textContainerInsetTop = textContainerInset.top
            methodSeparatorView.lineMaxX = gutterWidthService.gutterWidth + textContainerInset.left + pageGuideColumnOffset
            methodSeparatorView.frame = CGRect(x: 0, y: 0, width: separatorWidth, height: contentSize.height)
        }
        // The canvas was positioned before line heights settled. Replay the underlay so method
        // separators use the frame just assigned, matching the page-guide hairline.
        updateMetalCanvasPaintSpec()
        // Update the visible lines and line fragments. Clean up everything that is not in the viewport anymore.
        visibleLineIDs = appearedLineIDs
        let disappearedLineIDs = oldVisibleLineIDs.subtracting(appearedLineIDs)
        let disappearedLineFragmentIDs = oldVisibleLineFragmentIDs.subtracting(appearedLineFragmentIDs)
        for disappearedLineID in disappearedLineIDs {
            let lineController = lineControllerStorage[disappearedLineID]
            lineController?.cancelSyntaxHighlighting()
        }
        lineNumberLabelReuseQueue.enqueueViews(withKeys: disappearedLineIDs)
        paintBackend.removeFragments(ids: disappearedLineFragmentIDs)
        if let laidOutRows {
            evictDistantLineControllers(around: laidOutRows)
        }
        // Adjust the content offset on the Y-axis if necessary.
        if contentOffsetAdjustmentY != 0 {
            let contentOffsetAdjustment = CGPoint(x: 0, y: contentOffsetAdjustmentY)
            delegate?.layoutManager(self, didProposeContentOffsetAdjustment: contentOffsetAdjustment)
        }
        recentlyEditedLineIDs.removeAll()
        // Present is deferred to `layoutIfNeeded` after this disableActions transaction
        // commits — see `presentMetalCanvasIfNeeded()`.
    }

    private func presentMetalCanvasIfNeeded() {
        guard isMetalRenderingActive else {
            return
        }
        metalCanvasView?.presentIfDirty()
    }

    private func layoutLineNumberView(for line: DocumentLineNode, lineYPosition: CGFloat? = nil) {
        let lineNumberView = lineNumberLabelReuseQueue.dequeueView(forKey: line.id)
        if lineNumberView.superview == nil {
            lineNumbersContainerView.addSubview(lineNumberView)
        }
        let lineController = lineControllerStorage.getOrCreateLineController(for: line)
        let fontLineHeight = theme.lineNumberFont.lineHeight
        let xPosition = lineNumberColumnX
        var yPosition = textContainerInset.top + (lineYPosition ?? line.yPosition)
        // A lens above the line pushes its text down; the number follows the text.
        let topInset = lineController.topInset
        yPosition += topInset
        if lineController.numberOfLineFragments > 1 {
            // There are more than one line fragments, so we align the line number at the top.
            yPosition += (fontLineHeight * lineHeightMultiplier - fontLineHeight) / 2
        } else {
            // There's a single line fragment, so we center the line number in the height of the line.
            yPosition += (lineController.lineHeight - topInset - fontLineHeight) / 2
        }
        lineNumberView.text = "\(line.index + 1)"
        lineNumberView.font = theme.lineNumberFont
        lineNumberView.textColor = theme.lineNumberColor
        lineNumberView.decorationColor = gutterDecorationView.iconColor
        lineNumberView.decoration = lineNumberDecorations.isEmpty ? nil : lineNumberDecorations[line.index + 1]
        lineNumberView.frame = CGRect(x: xPosition, y: yPosition, width: lineNumberColumnWidth, height: fontLineHeight)
    }

    /// Move the transparent Metal canvas to the visible text rect (view-follows-viewport) and give
    /// the paint backend the viewport / cull rect / backing scale for this layout pass. No-op unless
    /// Metal is the active backend.
    ///
    /// The canvas is inset by ``totalGutterWidth`` so its opaque background solid never paints
    /// over the gutter (line numbers, fold ribbon) — see ``MetalCanvasGeometry``. Without this,
    /// `bringSubviewToFront(gutterContainerView)` in `TextView.layoutSubviews` cannot rescue the
    /// gutter: it is a no-op there because the gutter's superview is the scrolling document
    /// container, not the scroll view the canvas is a fixed overlay of.
    private func layoutMetalCanvas() {
        guard isMetalRenderingActive, let metalCanvasView else {
            return
        }
        // Overlay on the scroll view covers the visible rect and stays put while
        // `canvasFrame` (content space) tracks the viewport for projection.
        // Inside the clip view the same layer does not composite.
        let isScrollViewOverlay = metalCanvasView.superview === gutterParentView
        let (viewFrame, canvasFrame) = MetalCanvasGeometry.frames(
            viewport: viewport,
            gutterWidth: totalGutterWidth,
            isScrollViewOverlay: isScrollViewOverlay
        )
        metalCanvasView.frame = viewFrame
        paintBackend.setViewport(canvasFrame, canvasFrame: canvasFrame, scale: metalCanvasView.effectiveBackingScale)
        updateMetalCanvasPaintSpec()
    }

    private func updateMetalCanvasPaintSpec() {
        guard isMetalRenderingActive, let metalCanvasView else {
            return
        }
        let isScrollViewOverlay = metalCanvasView.superview === gutterParentView
        let (_, canvasFrame) = MetalCanvasGeometry.frames(
            viewport: viewport,
            gutterWidth: totalGutterWidth,
            isScrollViewOverlay: isScrollViewOverlay
        )
        let visiblePageGuide = pageGuideView.flatMap { view in
            view.superview == nil || view.isHidden ? nil : view
        }
        paintBackend.setCanvasPaintSpec(CanvasPaintSpec(
            frame: canvasFrame,
            backgroundColor: textInputView?.backgroundColor ?? .textBackgroundColor,
            lineSelectionRect: lineSelectionBackgroundView.isHidden ? nil : getLineSelectionRect(),
            lineSelectionColor: theme.selectedLineBackgroundColor,
            pageGuideFrame: visiblePageGuide?.frame,
            pageGuideHairlineWidth: visiblePageGuide?.hairlineWidth ?? 0,
            pageGuideHairlineColor: visiblePageGuide?.hairlineColor ?? .clear,
            pageGuideShadingColor: visiblePageGuide?.shadingColor ?? .clear,
            showsPageGuideShading: visiblePageGuide?.showReformattingGuideShading ?? false,
            lineBackgroundFills: lineBackgroundView.store.isEmpty ? [] : lineBackgroundView.fills(clip: canvasFrame),
            methodSeparatorFrames: methodSeparatorFrames(in: canvasFrame),
            methodSeparatorColor: methodSeparatorView.separatorColor,
            indentGuideFrames: showIndentGuides ? indentGuideView.guideFrames(clip: canvasFrame) : [],
            indentGuideColor: indentGuideView.guideColor,
            appearance: textInputView?.effectiveAppearance,
            colorSpace: metalCanvasView.effectiveColorSpace
        ))
    }

    /// Visible method-separator hairlines in content space. Empty when the feature is off; the
    /// AppKit view is hidden while Metal is active, so visibility is `showMethodSeparators`.
    private func methodSeparatorFrames(in canvasFrame: CGRect) -> [CGRect] {
        guard showMethodSeparators else {
            return []
        }
        return methodSeparatorView.separatorLineFrames(clip: canvasFrame.insetBy(dx: -2, dy: -2))
    }

    /// Rebuild the paint spec for every visible line fragment without running a full viewport
    /// layout. Used by display-only invalidation paths (`setNeedsDisplayOnLines`,
    /// `updateMarkedTextOnVisibleLines`). Cheap for the CG backend (it already re-`draw`s its views
    /// from `setNeedsDisplayOnLines`) so it only runs when Metal is active.
    private func upsertVisibleFragmentsForDisplayInvalidation() {
        guard isMetalRenderingActive else {
            return
        }
        for lineID in visibleLineIDs {
            upsertLineFragmentsForDisplay(lineID: lineID)
        }
        presentMetalCanvasIfNeeded()
    }

    private func upsertLineFragmentsForDisplay(lineID: DocumentLineNodeID) {
        guard isMetalRenderingActive, let lineController = lineControllerStorage[lineID] else {
            return
        }
        let layoutBounds = paddedInsetViewport
        let line = lineController.line
        let lineYPosition = line.yPosition
        let controllers = lineController.lineFragmentControllers(in: layoutBounds)
        for (index, lineFragmentController) in controllers.enumerated() {
            var frame: CGRect = .zero
            layoutLineFragmentView(
                for: lineFragmentController,
                lineID: lineID,
                lineLocation: line.location,
                lineYPosition: lineYPosition,
                isLastLineFragment: index == controllers.count - 1,
                lineEndsWithLineBreak: line.data.delimiterLength > 0,
                lineFragmentFrame: &frame
            )
        }
    }

    /// Whether any invisible-character marker could be visible. Skips the (potentially large)
    /// per-fragment substring fetch when the feature is entirely off.
    private var invisibleCharactersActive: Bool {
        let configuration = invisibleCharacterConfiguration
        return configuration.showTabs
            || configuration.showSpaces
            || configuration.showNonBreakingSpaces
            || configuration.showLineBreaks
            || configuration.showSoftLineBreaks
            || !configuration.warningCharacters.isEmpty
    }

    private func layoutLineFragmentView(
        for lineFragmentController: LineFragmentController,
        lineID: DocumentLineNodeID,
        lineLocation: Int,
        lineYPosition: CGFloat,
        isLastLineFragment: Bool,
        lineEndsWithLineBreak: Bool,
        lineFragmentFrame: inout CGRect
    ) {
        let lineFragment = lineFragmentController.lineFragment
        // The text starts after the room of a line-start chip; the paint backends draw the chip left of it.
        let inset = lineFragment.leadingInset
        let lineFragmentOrigin = CGPoint(x: leadingLineSpacing + inset, y: textContainerInset.top + lineYPosition + lineFragment.yPosition)
        let lineFragmentWidth = contentSizeService.contentWidth - leadingLineSpacing - inset - textContainerInset.right
        let lineFragmentSize = CGSize(width: lineFragmentWidth, height: lineFragment.scaledSize.height)
        lineFragmentFrame = CGRect(origin: lineFragmentOrigin, size: lineFragmentSize)
        var invisibles = InvisibleCharacterLayout.empty
        if invisibleCharactersActive {
            let fragmentRange = NSRange(location: lineLocation + lineFragment.visibleRange.location,
                                       length: lineFragment.visibleRange.length)
            if let fragmentString = stringView.substring(in: fragmentRange) {
                invisibles = InvisibleCharacterLayout.resolve(
                    fragmentString: fragmentString,
                    lineFragment: lineFragment,
                    configuration: invisibleCharacterConfiguration
                )
            }
        }
        let spec = LineFragmentPaintSpec(
            id: lineFragment.id,
            lineID: lineID,
            frame: lineFragmentFrame,
            leadingInset: inset,
            line: lineFragment.line,
            descent: lineFragment.descent,
            baseSize: lineFragment.baseSize,
            scaledSize: lineFragment.scaledSize,
            decorations: LineFragmentDecorations(
                highlighted: lineFragmentController.highlightedRangeFragments,
                markedRange: lineFragmentController.markedRange,
                markedColor: lineFragmentController.markedTextBackgroundColor,
                markedRadius: lineFragmentController.markedTextBackgroundCornerRadius,
                unfocusedAlpha: lineFragmentController.unfocusedAlpha,
                focusedRanges: lineFragmentController.focusedRanges,
                foldPlaceholder: lineFragmentController.foldPlaceholderText,
                foldPlaceholderColor: lineFragmentController.foldPlaceholderColor,
                foldPlaceholderBackgroundColor: lineFragmentController.foldPlaceholderBackgroundColor,
                inlayHints: lineFragmentController.inlayHints,
                fragmentRangeUpperBound: lineFragment.range.upperBound,
                typesetterOrigin: lineFragment.typesetterOrigin,
                endsWithLineBreak: isLastLineFragment && lineEndsWithLineBreak,
                invisibles: invisibles,
                invisibleFont: invisibleCharacterConfiguration.font,
                invisibleTextColor: invisibleCharacterConfiguration.textColor,
                invisibleWarningColor: invisibleCharacterConfiguration.warningBorderColor
            ),
            fallbackFont: theme.font as CTFont,
            fallbackColor: theme.textColor,
            appearance: textInputView?.effectiveAppearance,
            colorSpace: metalCanvasView?.effectiveColorSpace ?? .sRGB,
            lineRevision: lineFragment.revision,
            isSyntaxHighlightPending: lineControllerStorage[lineID]?.isSyntaxHighlightPending ?? false
        )
        paintBackend.upsertFragment(spec)
        if let lineFragmentView = cgPaintBackend.lineFragmentView(for: lineFragment.id) {
            lineFragmentController.lineFragmentView = lineFragmentView
        }
    }

    private func updateLineNumberColors() {
        let visibleViews = lineNumberLabelReuseQueue.visibleViews
        let selectionFrame = gutterSelectionBackgroundView.frame
        let isSelectionVisible = !gutterSelectionBackgroundView.isHidden
        for (_, lineNumberView) in visibleViews {
            if isSelectionVisible {
                let lineNumberFrame = lineNumberView.frame
                let isInSelection = lineNumberFrame.midY >= selectionFrame.minY && lineNumberFrame.midY <= selectionFrame.maxY
                lineNumberView.textColor = isInSelection && isEditing ? theme.selectedLinesLineNumberColor : theme.lineNumberColor
            } else {
                lineNumberView.textColor = theme.lineNumberColor
            }
        }
    }

    private func setupViewHierarchy() {
        // Remove views from view hierarchy
        lineSelectionBackgroundView.removeFromSuperview()
        lineBackgroundView.removeFromSuperview()
        methodSeparatorView.removeFromSuperview()
        indentGuideView.removeFromSuperview()
        metalCanvasView?.removeFromSuperview()
        linesContainerView.removeFromSuperview()
        gutterContainerView.removeFromSuperview()
        gutterBackgroundView.removeFromSuperview()
        gutterSelectionBackgroundView.removeFromSuperview()
        lineNumbersContainerView.removeFromSuperview()
        foldRibbonView.removeFromSuperview()
        gutterDecorationView.removeFromSuperview()
        lineMarkerView.removeFromSuperview()
        gutterAnnotationView.removeFromSuperview()
        changeStripeView.removeFromSuperview()
        paintBackend.removeFragments(ids: paintBackend.trackedFragmentIDs)
        // Add views to view hierarchy. When Metal is off the canvas sits *behind* the fragment
        // views (which paint the glyphs). When Metal is active it is a viewport-sized overlay on
        // the scroll view (`gutterParentView`) — a `CAMetalLayer` inside `NSClipView` does not
        // composite, which is the blank-editor symptom.
        textInputView?.addSubview(lineSelectionBackgroundView)
        // Over the current-line band (bands are translucent), under the glyphs.
        textInputView?.addSubview(lineBackgroundView)
        // Behind the glyph canvas (and its selection overlay), in front of the line-selection band.
        textInputView?.addSubview(methodSeparatorView)
        textInputView?.addSubview(indentGuideView)
        if isMetalRenderingActive {
            textInputView?.addSubview(linesContainerView)
            addMetalCanvasOverlay()
        } else {
            if let metalCanvasView {
                textInputView?.addSubview(metalCanvasView)
            }
            textInputView?.addSubview(linesContainerView)
        }
        gutterParentView?.addSubview(gutterContainerView)
        gutterContainerView.addSubview(gutterBackgroundView)
        gutterContainerView.addSubview(gutterSelectionBackgroundView)
        gutterContainerView.addSubview(gutterDecorationView)
        gutterContainerView.addSubview(gutterAnnotationView)
        gutterContainerView.addSubview(lineNumbersContainerView)
        gutterContainerView.addSubview(changeStripeView)
        gutterContainerView.addSubview(lineMarkerView)
        gutterContainerView.addSubview(foldRibbonView)
    }

    private func addMetalCanvasOverlay() {
        guard let metalCanvasView else {
            return
        }
        if let scrollView = gutterParentView as? EditorScrollView {
            scrollView.addFixedOverlaySubview(metalCanvasView)
        } else if let gutterParentView {
            gutterParentView.addSubview(metalCanvasView)
        } else {
            textInputView?.addSubview(metalCanvasView)
        }
    }

    /// Re-applies gutter visibility and schedules layout. Use after ``TextView/setState(_:addUndoAction:)``
    /// or other wholesale state swaps that can leave line-number views out of sync even when
    /// ``showLineNumbers`` stays `true` (its `didSet` does not re-fire for an unchanged value).
    func refreshGutterChrome() {
        updateShownViews()
        setNeedsLayout()
    }

    private func updateShownViews() {
        let selectedLength = selectedRange?.length ?? 0
        gutterBackgroundView.isHidden = !showLineNumbers
        lineNumbersContainerView.isHidden = !showLineNumbers
        foldRibbonView.isHidden = !showFoldingRibbon
        gutterDecorationView.isHidden = !showsGutterDecorationColumn
        lineMarkerView.isHidden = !showsLineMarkerColumn
        gutterAnnotationView.isHidden = !hasGutterAnnotations
        changeStripeView.isHidden = !showsGutterChangeStripe
        // Metal paints the hairline on the canvas. The AppKit view would sit under that opaque layer.
        methodSeparatorView.isHidden = !showMethodSeparators || isMetalRenderingActive
        indentGuideView.isHidden = !showIndentGuides || isMetalRenderingActive
        lineBackgroundView.isHidden = lineBackgroundView.store.isEmpty || isMetalRenderingActive
        gutterSelectionBackgroundView.isHidden = !lineSelectionDisplayType.shouldShowLineSelection || !showLineNumbers || !isEditing
        lineSelectionBackgroundView.isHidden = !lineSelectionDisplayType.shouldShowLineSelection || !isEditing || selectedLength > 0
    }

    private func applyFoldRibbonTheme() {
        foldRibbonView.chevronColor = theme.lineNumberColor
        foldRibbonView.scopeColor = theme.textColor.withAlphaComponent(0.5)
    }

    /// The line-number gutter uses the editor fill, not ``Theme/gutterBackgroundColor``, so it
    /// never reads as a separate slab beside the text (see ``updateMetalCanvasPaintSpec``).
    private func syncGutterBackgroundWithEditor() {
        let background = textInputView?.backgroundColor ?? .textBackgroundColor
        gutterBackgroundView.backgroundColor = background
        changeStripeView.apply(background: background)
    }
}

// MARK: - Marked Text
private extension LayoutManager {
    private func updateMarkedTextOnVisibleLines() {
        for lineID in visibleLineIDs {
            if let lineController = lineControllerStorage[lineID] {
                if let markedRange = markedRange {
                    let lineRange = NSRange(location: lineController.line.location, length: lineController.line.data.totalLength)
                    let localMarkedRange = markedRange.local(to: lineRange)
                    lineController.setMarkedTextOnLineFragments(localMarkedRange)
                } else {
                    lineController.setMarkedTextOnLineFragments(nil)
                }
            }
        }
        // `markedRange` didSet takes this path with no `layoutLinesInViewport`; refresh the Metal
        // paint specs so `unmarkText` and marked-range edits are not lost (no ID-only invalidate).
        upsertVisibleFragmentsForDisplayInvalidation()
        paintBackend.setNeedsDisplay()
    }
}

// MARK: - Memory Management
private extension LayoutManager {
    /// Bounds `LineControllerStorage`, which otherwise keeps a controller for every line ever laid
    /// out. Past the cap (8× the laid-out rows, at least
    /// `EditorPerformanceConstants.minimumRetainedLineControllers`) it keeps only rows within a
    /// margin of the viewport, so evictions are rare. The lines holding the selection's ends and
    /// marked text are kept too: caret rects and line-boundary moves read their typesetting
    /// without laying them out. Per-line widths in `ContentSizeService` are trimmed to the
    /// surviving lines alongside the controllers (the tracked longest line is always exempt),
    /// so paging a huge nowrap file no longer grows `lineWidths` without bound; re-laid-out
    /// lines re-record their widths through `setSize(of:to:)`, and the content width doesn't change.
    func evictDistantLineControllers(around laidOutRows: ClosedRange<Int>) {
        let laidOutCount = laidOutRows.count
        let limit = max(EditorPerformanceConstants.minimumRetainedLineControllers, laidOutCount * 8)
        guard lineControllerStorage.numberOfLineControllers > limit else {
            return
        }
        let margin = max(256, laidOutCount * 2)
        let keptRows = max(0, laidOutRows.lowerBound - margin) ... (laidOutRows.upperBound + margin)
        var pinned: Set<DocumentLineNodeID> = []
        for range in [selectedRange, markedRange].compactMap({ $0 }) {
            for location in [range.location, NSMaxRange(range)] {
                if let line = lineManager.line(containingCharacterAt: min(max(location, 0), stringView.length)) {
                    pinned.insert(line.id)
                }
            }
        }
        if lineControllerStorage.evictLineControllers(ifMoreThan: limit, keepingRows: keptRows, pinnedLineIDs: pinned) > 0 {
            var survivingIDs: Set<DocumentLineNodeID> = []
            for lineController in lineControllerStorage {
                survivingIDs.insert(lineController.line.id)
            }
            contentSizeService.removeLineWidths(exceptLinesWithID: survivingIDs)
            lineManager.releaseUnreferencedHandles()
        }
    }

}
