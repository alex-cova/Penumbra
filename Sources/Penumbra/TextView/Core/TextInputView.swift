import Foundation
@preconcurrency import AppKit
// swiftlint:disable file_length
import Combine
import EditorIntelligence
import simd

@MainActor
protocol TextInputViewDelegate: AnyObject {
    func textInputViewWillBeginEditing(_ view: TextInputView)
    func textInputViewDidBeginEditing(_ view: TextInputView)
    func textInputViewDidEndEditing(_ view: TextInputView)
    func textInputViewDidCancelBeginEditing(_ view: TextInputView)
    func textInputViewDidChange(_ view: TextInputView)
    func textInputViewDidChangeSelection(_ view: TextInputView)
    func textInputView(_ view: TextInputView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool
    func textInputViewDidInvalidateContentSize(_ view: TextInputView)
    func textInputViewDidRequestLayoutFlush(_ view: TextInputView)
    func textInputView(_ view: TextInputView, didProposeContentOffsetAdjustment contentOffsetAdjustment: CGPoint)
    func textInputView(_ view: TextInputView, didRequestScrollBy delta: CGPoint)
    func textInputViewDidChangeGutterWidth(_ view: TextInputView)
    func textInputViewDidBeginFloatingCursor(_ view: TextInputView)
    func textInputViewDidEndFloatingCursor(_ view: TextInputView)
    func textInputViewDidUpdateMarkedRange(_ view: TextInputView)
    func textInputView(_ view: TextInputView, canReplaceTextIn highlightedRange: HighlightedRange) -> Bool
    func textInputView(_ view: TextInputView, replaceTextIn highlightedRange: HighlightedRange)
    func textInputViewIsSelectable(_ view: TextInputView) -> Bool
    func textInputViewIsEditable(_ view: TextInputView) -> Bool
    func textInputView(_ view: TextInputView, didRequestSelectionInteraction enabled: Bool)
    func textInputViewDidRequestToggleFindPanel(_ view: TextInputView, mode: FindPanelMode)
    func textInputView(_ view: TextInputView, didRequestFindStepForward forward: Bool)
    func textInputView(_ view: TextInputView, shouldInterceptKeyDown event: NSEvent) -> Bool
    func textInputView(_ view: TextInputView, didReceiveKeyDown event: NSEvent)
    /// Asks the host to perform a keymap action the editor core does not handle itself
    /// (e.g. `.searchEverywhere`, `.goToDefinition`). Return `true` if consumed.
    func textInputView(_ view: TextInputView, didRequestAction action: EditorActionID) -> Bool
    func textInputViewDidReceiveCaretRepositioningClick(_ view: TextInputView)
    func textInputViewDidFinishSyntaxParse(_ view: TextInputView)
    func textInputView(_ view: TextInputView, didChangeContent change: TextContentChange)
}

// swiftlint:disable:next type_body_length
final class TextInputView: EditorView {
    /// Modifier changes (Command pressed or released) for Cmd-hover navigation. The text input
    /// is first responder, so it — not the enclosing scroll view — receives `flagsChanged`.
    var onFlagsChanged: ((NSEvent) -> Void)?
    /// Fired after every `insertText(_:)` / `deleteBackward()`, including auto-paired characters
    /// whose insertion bypasses the editor delegate. Completion keys its auto-popup off this.
    var onTypingEvent: ((TextViewTypingEvent) -> Void)?

    // MARK: - EditorTextInput
    var selectedTextRange: EditorTextRange? {
        get {
            if let range = _selectedRange {
                return IndexedRange(range)
            } else {
                return nil
            }
        }
        set {
            let newRange = (newValue as? IndexedRange)?.range.nonNegativeLength
            let sanitizedRange = sanitizedSelection(newRange)
            if sanitizedRange != _selectedRange || multiSelectionController.hasMultipleSelections {
                notifyDelegateAboutSelectionChangeInLayoutSubviews = true
                if !isApplyingMultipleSelectionUpdate {
                    setSingleSelection(sanitizedRange)
                }
                _selectedRange = sanitizedRange
                if !isApplyingSnippetSelection && !isApplyingMultipleSelectionUpdate {
                    invalidateSnippetSessionIfSelectionLeftStops(sanitizedRange.map { [$0] } ?? [])
                }
            }
        }
    }
    private(set) var markedTextRange: EditorTextRange? {
        get {
            if let imeMarkedRange = imeMarkedRange {
                return IndexedRange(imeMarkedRange)
            } else {
                return nil
            }
        }
        set {
            imeMarkedRange = (newValue as? IndexedRange)?.range.nonNegativeLength
        }
    }
    var markedTextStyle: [NSAttributedString.Key: Any]?
    var beginningOfDocument: EditorTextPosition {
        IndexedPosition(index: 0)
    }
    var endOfDocument: EditorTextPosition {
        IndexedPosition(index: stringView.length)
    }
    var hasText: Bool {
        stringView.length > 0
    }
    var tokenizer: EditorTextInputTokenizer {
        customTokenizer
    }
    private lazy var customTokenizer = TextInputStringTokenizer(stringView: stringView,
                                                                lineManager: lineManager,
                                                                lineControllerStorage: lineControllerStorage)
    @objc var insertionPointColor: NSColor = .label {
        didSet {
            if insertionPointColor != oldValue {
                selectionOverlayController.updateColors()
                selectionOverlayController.updateLayout()
            }
        }
    }
    var caretShape: CaretShape = .bar {
        didSet {
            if caretShape != oldValue {
                selectionOverlayController.updateLayout()
            }
        }
    }
    var caretBlinkingEnabled = true {
        didSet {
            if caretBlinkingEnabled != oldValue {
                selectionOverlayController.caretAnimationSettingsDidChange()
            }
        }
    }
    var caretBlinkInterval: TimeInterval = 0.5 {
        didSet {
            if caretBlinkInterval != oldValue {
                selectionOverlayController.caretAnimationSettingsDidChange()
            }
        }
    }
    var smoothCaretBlinking = false {
        didSet {
            if smoothCaretBlinking != oldValue {
                selectionOverlayController.caretAnimationSettingsDidChange()
            }
        }
    }
    var smoothCaretMovement = false
    /// The painted caret spans the full line height, including line spacing. On by default.
    /// `caretRect(at:)` and selection geometry stay on the text-height bar either way.
    var usesFullLineHeightCaret = true {
        didSet {
            if usesFullLineHeightCaret != oldValue {
                caretRectService.usesFullLineHeightCaret = usesFullLineHeightCaret
                selectionOverlayController.updateLayout()
            }
        }
    }
    @objc var selectionBarColor: NSColor = .label {
        didSet {
            if selectionBarColor != oldValue {
                selectionOverlayController.updateColors()
            }
        }
    }
    @objc var selectionHighlightColor: NSColor = NSColor(srgbRed: 59 / 255, green: 130 / 255, blue: 246 / 255, alpha: 1) {
        didSet {
            if selectionHighlightColor != oldValue {
                // Colors only — do not call updateLayout(). Theme is often applied
                // mid-setState after stringView is swapped but before lineManager is,
                // and caretRect(at:) force-unwraps a line lookup that can fail then.
                selectionOverlayController.updateColors()
            }
        }
    }
    var isEditing = false {
        didSet {
            if isEditing != oldValue {
                layoutManager.isEditing = isEditing
                selectionOverlayController.editingDidChange(isEditing: isEditing)
            }
        }
    }
    override var undoManager: UndoManager? {
        timedUndoManager
    }

    // MARK: - Appearance
    var theme: Theme {
        didSet {
            applyThemeToChildren()
        }
    }
    var showLineNumbers = false {
        didSet {
            if showLineNumbers != oldValue {
                caretRectService.showLineNumbers = showLineNumbers
                gutterWidthService.showLineNumbers = showLineNumbers
                layoutManager.showLineNumbers = showLineNumbers
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    /// Display-only labels drawn inline (see ``InlayHint``). They are kept where they are through
    /// edits, and dropped when the document is replaced.
    private var rebasingInlayOffsets = false
    var inlayHints: [InlayHint] = [] {
        didSet {
            if !rebasingInlayOffsets, inlayHints != oldValue {
                inlayHintsDidChange()
            }
        }
    }
    /// A second set of hints from another source (the debugger's values), shown with
    /// ``inlayHints`` so neither replaces the other.
    var supplementaryInlayHints: [InlayHint] = [] {
        didSet {
            if !rebasingInlayOffsets, supplementaryInlayHints != oldValue {
                inlayHintsDidChange()
            }
        }
    }
    /// The inline completion ghost, kept apart from the provider hints so setting or
    /// clearing it re-typesets only the caret's line.
    var inlineCompletion: InlineCompletionPresentation? {
        didSet {
            if inlineCompletion != oldValue {
                inlayHintsDidChange()
            }
        }
    }

    /// The caret sits at an inlay hint's offset but is drawn in front of the hint's chip instead of
    /// after it. Plain ←/→ step over a chip in two moves (before it, then after it) without changing
    /// the offset; any other selection change puts the caret after the chip again.
    var caretIsBeforeInlayHint = false
    var hasInlayHints: Bool { !layoutManager.inlayHints.isEmpty }

    /// The lenses above declarations (see ``CodeVisionLens``). They are kept on their lines through
    /// edits and dropped when the document is replaced.
    var codeVisionLenses: [CodeVisionLens] {
        get {
            layoutManager.codeVisionStore.lenses.map { lens in
                CodeVisionLens(utf16Offset: lineManager.location(ofRow: lens.row) + lens.column, entries: lens.entries)
            }
        }
        set {
            let lenses: [CodeVisionStore.Lens] = newValue.compactMap { lens in
                guard lens.utf16Offset >= 0, lens.utf16Offset <= documentLength,
                      let row = lineManager.row(containingCharacterAt: lens.utf16Offset) else { return nil }
                return CodeVisionStore.Lens(row: row, column: lens.utf16Offset - lineManager.location(ofRow: row), entries: lens.entries)
            }
            layoutManager.setCodeVision(lenses)
        }
    }

    var codeVisionStore: CodeVisionStore { layoutManager.codeVisionStore }

    var onCodeVisionChanged: (() -> Void)? {
        get { layoutManager.onCodeVisionChanged }
        set { layoutManager.onCodeVisionChanged = newValue }
    }

    /// The room of the inlay hint in front of the character at `location`, or 0.
    func inlayHint(atAnchor offset: Int) -> InlayHint? {
        inlayHints.first { $0.utf16Offset == offset }
    }

    func inlayHint(at point: CGPoint) -> InlayHint? {
        guard !inlayHints.isEmpty, let anchor = layoutManager.inlayHintAnchor(at: point) else { return nil }
        return inlayHint(atAnchor: anchor)
    }

    func inlayHintWidth(atLocation location: Int) -> CGFloat {
        layoutManager.inlayHintWidth(atLocation: location)
    }

    /// Called for a ⌘-click on a part of an inlay hint's label that leads somewhere. Returns whether it took the click.
    var inlayHintPartClickHandler: ((InlayHint, InlayHintLabelPart) -> Bool)?

    /// The label part under `point`, if the point is on a chip and over a part that carries a target.
    func inlayHintPart(at point: CGPoint) -> (hint: InlayHint, part: InlayHintLabelPart)? {
        guard !inlayHints.isEmpty, let hit = layoutManager.inlayLabelHit(at: point),
              let hint = inlayHint(atAnchor: hit.anchor),
              let part = hint.parts.first(where: { NSLocationInRange(hit.labelOffset, $0.range) }) else { return nil }
        return (hint, part)
    }

    /// The linked label part drawn underlined while ⌘ is held over it, as the anchor of its chip and the
    /// part's range in the label. Setting it redraws the chip's line only.
    var hoveredInlayPart: (anchor: Int, range: NSRange)? {
        get { layoutManager.hoveredInlayPart }
        set { layoutManager.hoveredInlayPart = newValue }
    }

    /// Redraws the caret after ``caretIsBeforeInlayHint`` changed without the selection moving.
    func inlayCaretAffinityDidChange() {
        selectionOverlayController.selectionDidChange()
    }

    /// Draw inlay hints in the editor font (one point smaller) instead of the system UI font.
    var inlayHintsUseEditorFont = false {
        didSet {
            if inlayHintsUseEditorFont != oldValue {
                updateInlayHintAppearance()
            }
        }
    }

    /// Finds hints for the VoiceOver rotor (see `TextInputView+InlayAccessibility`).
    lazy var inlayRotorDelegate = InlayHintRotorDelegate(input: self)

    /// Points added to the hint font's size (the user's setting).
    var inlayHintsSizeAdjustment: CGFloat = 0 {
        didSet {
            if inlayHintsSizeAdjustment != oldValue { updateInlayHintAppearance() }
        }
    }

    /// A multiplier of the chip background's alpha: 0 draws no background.
    var inlayHintsBackgroundOpacity: CGFloat = 1 {
        didSet {
            if inlayHintsBackgroundOpacity != oldValue { updateInlayHintAppearance() }
        }
    }

    /// The color family of chip text.
    var inlayHintsForeground: InlayHintForeground = .theme {
        didSet {
            if inlayHintsForeground != oldValue { updateInlayHintAppearance() }
        }
    }

    /// Whether type hints get their own color, apart from parameter names.
    var inlayHintsDistinguishTypes = false {
        didSet {
            if inlayHintsDistinguishTypes != oldValue { updateInlayHintAppearance() }
        }
    }

    var inlayHintAppearanceForTesting: InlayHintAppearance { layoutManager.inlayHintAppearance }
    var layoutManagerForTesting: LayoutManager { layoutManager }

    /// Whether `location` is the start of a line that has no characters besides its line break. A tree
    /// lookup, not a read of the text.
    func isEmptyLine(atLocation location: Int) -> Bool {
        guard let line = lineManager.line(containingCharacterAt: location) else { return false }
        return line.location == location && line.data.length == 0
    }

    private func updateInlayHintAppearance() {
        layoutManager.inlayHintAppearance = InlayHintAppearance.make(
            theme: theme, useEditorFont: inlayHintsUseEditorFont,
            sizeAdjustment: inlayHintsSizeAdjustment, backgroundOpacity: inlayHintsBackgroundOpacity,
            foreground: inlayHintsForeground, distinguishTypes: inlayHintsDistinguishTypes
        )
    }

    private func inlayHintsDidChange(editedLines: Set<DocumentLineNode>? = nil) {
        var merged = InlayHintIndex.normalized(supplementaryInlayHints.isEmpty ? inlayHints : inlayHints + supplementaryInlayHints)
        if let inlineCompletion, !inlineCompletion.firstLine.isEmpty {
            let hint = InlayHint(utf16Offset: inlineCompletion.utf16Offset, label: inlineCompletion.firstLine, kind: .inlineCompletion)
            let index = merged.firstIndex { $0.utf16Offset > hint.utf16Offset } ?? merged.endIndex
            merged.insert(hint, at: index)
        }
        layoutManager.setInlayHints(merged, editedLines: editedLines)
        // Reserve room under the caret's row for the ghost's extra lines (multi-line
        // suggestions); only that row ever gets it, and clearing restores the layout.
        if let inlineCompletion, !inlineCompletion.extraLines.isEmpty,
           let row = lineManager.row(containingCharacterAt: inlineCompletion.utf16Offset) {
            layoutManager.setInlineCompletionInset(row: row, extraLineCount: inlineCompletion.extraLines.count)
        } else {
            layoutManager.setInlineCompletionInset(row: nil, extraLineCount: 0)
        }
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }
    /// ⌘←/→ and Home/End go to the first non-whitespace character / before trailing whitespace
    /// first (see ``LineBoundaryNavigator``) instead of straight to the row boundary.
    var isSmartHomeEnabled = true
    /// ⌥←/→ and ⌥⌫/⌦ also stop at camel-case humps (see ``WordCaretStops``).
    var isCamelHumpsNavigationEnabled = false
    var isLineFoldingEnabled = false {
        didSet {
            if isLineFoldingEnabled != oldValue {
                codeFoldingManager.isEnabled = isLineFoldingEnabled
                gutterWidthService.showFoldingRibbon = isLineFoldingEnabled
                layoutManager.showFoldingRibbon = isLineFoldingEnabled
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var foldingProviderOverride: FoldingProviding? {
        get { codeFoldingManager.overrideProvider }
        set {
            codeFoldingManager.overrideProvider = newValue
            layoutManager.setNeedsLayout()
            setNeedsLayout()
        }
    }
    var isFocusModeEnabled = false {
        didSet {
            if isFocusModeEnabled != oldValue {
                focusModeController.isEnabled = isFocusModeEnabled
                updateFocusModeIfNeeded()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var focusGranularity: FocusGranularity {
        get {
            focusModeController.granularity
        }
        set {
            if newValue != focusModeController.granularity {
                focusModeController.granularity = newValue
                updateFocusModeIfNeeded()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var unfocusedTextAlpha: CGFloat {
        get {
            focusModeController.unfocusedAlpha
        }
        set {
            let clamped = min(max(newValue, 0), 1)
            if clamped != focusModeController.unfocusedAlpha {
                focusModeController.unfocusedAlpha = clamped
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var focusedRanges: [NSRange] {
        focusModeController.focusedRanges
    }
    var lineSelectionDisplayType: LineSelectionDisplayType {
        get {
            layoutManager.lineSelectionDisplayType
        }
        set {
            layoutManager.lineSelectionDisplayType = newValue
            layoutManager.setNeedsLayout()
            setNeedsLayout()
            scheduleDeferredLayoutIfNeeded()
        }
    }
    var showTabs: Bool {
        get {
            invisibleCharacterConfiguration.showTabs
        }
        set {
            if newValue != invisibleCharacterConfiguration.showTabs {
                invisibleCharacterConfiguration.showTabs = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var showSpaces: Bool {
        get {
            invisibleCharacterConfiguration.showSpaces
        }
        set {
            if newValue != invisibleCharacterConfiguration.showSpaces {
                invisibleCharacterConfiguration.showSpaces = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var showNonBreakingSpaces: Bool {
        get {
            invisibleCharacterConfiguration.showNonBreakingSpaces
        }
        set {
            if newValue != invisibleCharacterConfiguration.showNonBreakingSpaces {
                invisibleCharacterConfiguration.showNonBreakingSpaces = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var showLineBreaks: Bool {
        get {
            invisibleCharacterConfiguration.showLineBreaks
        }
        set {
            if newValue != invisibleCharacterConfiguration.showLineBreaks {
                invisibleCharacterConfiguration.showLineBreaks = newValue
                invalidateLines()
                layoutManager.setNeedsLayout()
                layoutManager.setNeedsDisplayOnLines()
                setNeedsLayout()
            }
        }
    }
    var showSoftLineBreaks: Bool {
        get {
            invisibleCharacterConfiguration.showSoftLineBreaks
        }
        set {
            if newValue != invisibleCharacterConfiguration.showSoftLineBreaks {
                invisibleCharacterConfiguration.showSoftLineBreaks = newValue
                invalidateLines()
                layoutManager.setNeedsLayout()
                layoutManager.setNeedsDisplayOnLines()
                setNeedsLayout()
            }
        }
    }
    var warningCharacters: Set<Character> {
        get {
            invisibleCharacterConfiguration.warningCharacters
        }
        set {
            if newValue != invisibleCharacterConfiguration.warningCharacters {
                invisibleCharacterConfiguration.warningCharacters = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var tabSymbol: String {
        get {
            invisibleCharacterConfiguration.tabSymbol
        }
        set {
            if newValue != invisibleCharacterConfiguration.tabSymbol {
                invisibleCharacterConfiguration.tabSymbol = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var spaceSymbol: String {
        get {
            invisibleCharacterConfiguration.spaceSymbol
        }
        set {
            if newValue != invisibleCharacterConfiguration.spaceSymbol {
                invisibleCharacterConfiguration.spaceSymbol = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var nonBreakingSpaceSymbol: String {
        get {
            invisibleCharacterConfiguration.nonBreakingSpaceSymbol
        }
        set {
            if newValue != invisibleCharacterConfiguration.nonBreakingSpaceSymbol {
                invisibleCharacterConfiguration.nonBreakingSpaceSymbol = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var lineBreakSymbol: String {
        get {
            invisibleCharacterConfiguration.lineBreakSymbol
        }
        set {
            if newValue != invisibleCharacterConfiguration.lineBreakSymbol {
                invisibleCharacterConfiguration.lineBreakSymbol = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var softLineBreakSymbol: String {
        get {
            invisibleCharacterConfiguration.softLineBreakSymbol
        }
        set {
            if newValue != invisibleCharacterConfiguration.softLineBreakSymbol {
                invisibleCharacterConfiguration.softLineBreakSymbol = newValue
                layoutManager.setNeedsDisplayOnLines()
            }
        }
    }
    var indentStrategy: IndentStrategy = .tab(length: 2) {
        didSet {
            if indentStrategy != oldValue {
                indentController.indentStrategy = indentStrategy
                refreshIndentGuides()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
                // Do not call layoutIfNeeded() here — SwiftUI updateNSView often
                // assigns indentStrategy mid-pass; forcing layout aborts AppKit.
            }
        }
    }
    var gutterLeadingPadding: CGFloat = 2 {
        didSet {
            if gutterLeadingPadding != oldValue {
                gutterWidthService.gutterLeadingPadding = gutterLeadingPadding
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var gutterTrailingPadding: CGFloat = 2 {
        didSet {
            if gutterTrailingPadding != oldValue {
                gutterWidthService.gutterTrailingPadding = gutterTrailingPadding
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var gutterMinimumCharacterCount: Int = 2 {
        didSet {
            if gutterMinimumCharacterCount != oldValue {
                gutterWidthService.gutterMinimumCharacterCount = gutterMinimumCharacterCount
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var textContainerInset: NSEdgeInsets {
        get {
            layoutManager.textContainerInset
        }
        set {
            if newValue != layoutManager.textContainerInset {
                caretRectService.textContainerInset = newValue
                selectionRectService.textContainerInset = newValue
                contentSizeService.textContainerInset = newValue
                layoutManager.textContainerInset = newValue
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var isLineWrappingEnabled: Bool {
        get {
            layoutManager.isLineWrappingEnabled
        }
        set {
            if newValue != layoutManager.isLineWrappingEnabled {
                contentSizeService.isLineWrappingEnabled = newValue
                layoutManager.isLineWrappingEnabled = newValue
                invalidateLines()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var lineBreakMode: LineBreakMode = .byWordWrapping {
        didSet {
            if lineBreakMode != oldValue {
                invalidateLines()
                contentSizeService.invalidateContentSize()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var gutterWidth: CGFloat {
        gutterWidthService.gutterWidth
    }
    var lineHeightMultiplier: CGFloat = TextView.defaultLineHeightMultiplier {
        didSet {
            if lineHeightMultiplier != oldValue {
                selectionRectService.lineHeightMultiplier = lineHeightMultiplier
                caretRectService.lineHeightMultiplier = lineHeightMultiplier
                layoutManager.lineHeightMultiplier = lineHeightMultiplier
                invalidateLines()
                applyEstimatedLineHeight()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    var kern: CGFloat = 0 {
        didSet {
            if kern != oldValue {
                invalidateLines()
                pageGuideController.kern = kern
                refreshIndentGuides()
                contentSizeService.invalidateContentSize()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    /// Plans a character typed at several carets when a character pair applies at any of them
    /// (`TextView` sets it). Gets the ranges in descending order and returns one plan per range in
    /// that order; nil means no pair applies (the plain path runs), an empty array refuses the edit.
    var planMultiCaretInsertion: ((_ text: String, _ ranges: [NSRange]) -> [MultiCaretInsertion]?)?
    /// What assistive apps call the editor (``TextView/accessibilityEditorLabel``).
    var accessibilityEditorLabel: String?
    /// Accessibility notifications posted, for tests.
    var accessibilityValueChangedPosts = 0
    var accessibilitySelectionChangedPosts = 0
    var characterPairs: [CharacterPair] = [] {
        didSet {
            maximumLeadingCharacterPairComponentLength = characterPairs.map(\.leading.utf16.count).max() ?? 0
        }
    }
    var characterPairTrailingComponentDeletionMode: CharacterPairTrailingComponentDeletionMode = .disabled
    var enterHandlerDelegates: [EnterHandlerDelegate] {
        get { indentController.enterHandlerDelegates }
        set { indentController.enterHandlerDelegates = newValue }
    }
    var insertsClosingBraceOnEnter: Bool {
        get { indentController.insertsClosingBraceOnEnter }
        set { indentController.insertsClosingBraceOnEnter = newValue }
    }
    var continuesLineCommentsOnEnter: Bool {
        get { indentController.continuesLineCommentsOnEnter }
        set { indentController.continuesLineCommentsOnEnter = newValue }
    }
    var continuesMarkdownListsOnEnter: Bool {
        get { indentController.continuesMarkdownListsOnEnter }
        set { indentController.continuesMarkdownListsOnEnter = newValue }
    }
    var showPageGuide = false {
        didSet {
            if showPageGuide != oldValue {
                if showPageGuide {
                    addSubview(pageGuideController.guideView)
                    sendSubviewToBack(pageGuideController.guideView)
                    setNeedsLayout()
                } else {
                    pageGuideController.guideView.removeFromSuperview()
                    setNeedsLayout()
                }
                layoutManager.setNeedsLayout()
                scheduleDeferredLayoutIfNeeded()
            }
        }
    }
    /// Always Metal: true once the renderer is created for the canvas.
    var isMetalRenderingActive: Bool { layoutManager.isMetalRenderingActive }
    var onMetalRenderingFailure: ((String) -> Void)? {
        didSet {
            // The renderer is created during init, before a host can listen.
            if !isMetalRenderingActive {
                onMetalRenderingFailure?(MetalContext.shared.failureReason ?? "Metal rendering failed")
            }
        }
    }
    let metalCanvasView = MetalTextCanvasView(frame: .zero)

    /// Backing-scale change: the glyph atlas keys embed the scale, so trigger a relayout that
    /// re-hands the new scale to the renderer (which drops the atlas and re-extracts).
    func handleBackingPropertiesChange() {
        layoutManager.setNeedsLayout()
        setNeedsLayout()
        scheduleDeferredLayoutIfNeeded()
    }

    /// `EditorView.layout` does not recurse into children, and SwiftUI / Auto Layout hosts often
    /// do not call `layoutIfNeeded` on `TextInputView` after `setNeedsLayout`. Without a
    /// deferred flush, Metal glyph upserts and `presentIfDirty` wait until a resize forces
    /// `TextView.layoutSubviews`.
    func scheduleDeferredLayoutIfNeeded() {
        guard !deferredLayoutScheduled else {
            return
        }
        PenumbraSignposts.event("TextInputView.deferredLayoutScheduled")
        deferredLayoutScheduled = true
        if let delegate {
            delegate.textInputViewDidRequestLayoutFlush(self)
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.performDeferredLayoutFlush()
        }
    }

    private var deferredLayoutScheduled = false

    func performDeferredLayoutFlush() {
        guard deferredLayoutScheduled else {
            return
        }
        PenumbraSignposts.event("TextInputView.deferredLayoutFlushed")
        deferredLayoutScheduled = false
        setNeedsLayout()
        layoutSubtreeIfNeeded()
        layoutIfNeeded()
        metalCanvasView.presentIfDirty()
    }

    func placeSelectionChromeAboveMetalCanvas() {
        selectionOverlayController.placeAboveMetalCanvas()
    }

    /// Debug/PerfHarness snapshot of the Metal backend, or `nil` when Metal is inactive.
    var metalDebugStats: MetalRenderer.DebugStats? {
        layoutManager.metalDebugStats
    }

    var metalPaintGeneration: UInt64 {
        layoutManager.metalPaintGeneration
    }

    var metalAtlasCensus: (nonzero: Int, total: Int, pages: Int)? {
        layoutManager.metalAtlasCensus
    }

    /// Glyph instance colors Metal currently holds for the line at `location` (or every fragment
    /// when `location` is `nil`). Debug/test only.
    func metalDebugGlyphColors(atLocation location: Int? = nil) -> [SIMD4<Float>] {
        let lineID = location.flatMap { lineManager.line(containingCharacterAt: $0)?.id }
        return layoutManager.metalDebugGlyphColors(forLineID: lineID)
    }

    func metalDebugGlyphOrigins(atLocation location: Int? = nil) -> [SIMD2<Float>] {
        let lineID = location.flatMap { lineManager.line(containingCharacterAt: $0)?.id }
        return layoutManager.metalDebugGlyphOrigins(forLineID: lineID)
    }

    /// Offscreen render of the opaque Metal glyph canvas. Snapshot tests / PerfHarness.
    func captureMetalSnapshot() -> NSBitmapImageRep? {
        guard isMetalRenderingActive else {
            return nil
        }
        return metalCanvasView.captureSnapshot()
    }

    /// Presented drawable readback. Requires `allowsMetalDrawableCapture` before init.
    func captureMetalPresentedLayer() -> NSBitmapImageRep? {
        guard isMetalRenderingActive else {
            return nil
        }
        return metalCanvasView.capturePresentedLayer()
    }

    var pageGuideColumn: Int {
        get {
            pageGuideController.column
        }
        set {
            if newValue != pageGuideController.column {
                pageGuideController.column = newValue
                layoutManager.setNeedsLayout()
                setNeedsLayout()
                scheduleDeferredLayoutIfNeeded()
            }
        }
    }
    var showReformattingGuideShading: Bool {
        get {
            pageGuideController.guideView.showReformattingGuideShading
        }
        set {
            pageGuideController.guideView.showReformattingGuideShading = newValue
            layoutManager.setNeedsLayout()
            setNeedsLayout()
            scheduleDeferredLayoutIfNeeded()
        }
    }
    private var estimatedLineHeight: CGFloat {
        theme.font.totalLineHeight * lineHeightMultiplier
    }
    var highlightedRanges: [HighlightedRange] {
        get {
            emphasisManager.userHighlightedRanges
        }
        set {
            if newValue != emphasisManager.userHighlightedRanges {
                emphasisManager.userHighlightedRanges = newValue
                layoutManager.setNeedsLayout()
                setNeedsLayout()
            }
        }
    }
    let emphasisManager = EmphasisManager()
    var diagnostics: [TextViewDiagnostic] {
        get {
            diagnosticEmphasisController.diagnostics
        }
        set {
            diagnosticEmphasisController.setDiagnostics(newValue)
        }
    }
    var bracketHighlightPairs: [CharacterPair]?
    var bracketPairEmphasis: BracketPairEmphasis?

    // MARK: - Contents
    weak var delegate: TextInputViewDelegate?
    var string: NSString {
        get {
            stringView.string
        }
        set {
            if newValue != stringView.string {
                forgetPositionsInReplacedText()
                stringView.string = newValue
                lineManager.rebuild()
                if let oldSelectedRange = selection {
                    selection = safeSelectionRange(from: oldSelectedRange)
                }
                // Same wholesale replacement as `setState`: the old occurrence ranges
                // no longer describe this text, and no selection change fires when the
                // caret is unchanged.
                occurrenceHighlightController.documentDidChange(selectedRange: selection, isMultiCaret: isMultiCursorActive)
                // `rebuild()` recycles `DocumentLineNodeID`s (they restart at 1), and this setter
                // mutates `stringView` / `lineManager` in place rather than swapping in fresh
                // objects the way `setState` does — so the identity-triggered didSets that would
                // normally drop these caches never fire. Clear them explicitly, or a recycled id
                // resurrects the previous document's typeset line (stale `attributedString`,
                // line fragments, height), which paints old glyphs at the new lines' positions.
                lineControllerStorage.removeAllLineControllers()
                contentSizeService.reset()
                gutterWidthService.invalidateLineNumberWidth()
                invalidateLines()
                layoutManager.setNeedsLayout()
                setNeedsLayout()
                undoManager?.removeAllActions()
                startFullParse()
            }
        }
    }
    var viewport: CGRect {
        get {
            layoutManager.viewport
        }
        set {
            if newValue != layoutManager.viewport {
                layoutManager.setViewport(newValue)
                // Must dirty the view: EditorView.layout does not recurse into children,
                // and scroll updates contentOffset → viewport without a parent layout
                // pass. Without this, layoutLinesInViewport never runs and scrolled
                // regions stay blank.
                setNeedsLayout()
                ensureViewportSyntaxParse()
            }
        }
    }
    var scrollViewWidth: CGFloat = 0 {
        didSet {
            if scrollViewWidth != oldValue {
                contentSizeService.scrollViewWidth = scrollViewWidth
                layoutManager.scrollViewWidth = scrollViewWidth
                // Assigned from TextView.layoutSubviews — defer line invalidation so we
                // do not rebuild fragments mid-pass.
                if isLineWrappingEnabled {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.invalidateLines()
                        self.layoutManager.setNeedsLayout()
                        self.setNeedsLayout()
                    }
                }
            }
        }
    }
    var contentSize: CGSize {
        contentSizeService.contentSize
    }
    @nonobjc var selection: NSRange? {
        get {
            _selectedRange
        }
        set {
            let sanitizedRange = sanitizedSelection(newValue)
            if sanitizedRange != _selectedRange || multiSelectionController.hasMultipleSelections {
                if !isApplyingMultipleSelectionUpdate {
                    setSingleSelection(sanitizedRange)
                }
                _selectedRange = sanitizedRange
                if !isApplyingSnippetSelection && !isApplyingMultipleSelectionUpdate {
                    invalidateSnippetSessionIfSelectionLeftStops(sanitizedRange.map { [$0] } ?? [])
                }
                // Defer host notification — callers often assign selection during
                // setState / updateNSView / layout, and sync callbacks re-enter AppKit.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.textInputViewDidChangeSelection(self)
                }
            }
        }
    }

    var selectedRanges: [NSRange] {
        get {
            if multiSelectionController.selections.isEmpty {
                return selection.map { [$0] } ?? []
            }
            return multiSelectionController.selections
        }
        set {
            applySelectedRanges(newValue)
        }
    }

    var isMultiCursorActive: Bool {
        multiSelectionController.hasMultipleSelections
    }

    private var _selectedRange: NSRange? {
        didSet {
            if _selectedRange != oldValue {
                caretIsBeforeInlayHint = false
                if !isApplyingMultipleSelectionUpdate,
                   let selectedRange = _selectedRange,
                   multiSelectionController.selections != [selectedRange] {
                    setSingleSelection(selectedRange)
                }
                if !isApplyingBlockSelectionUpdate, blockSelectionController.isActive, !blockSelectionController.isStickyModeEnabled {
                    blockSelectionController.end()
                }
                layoutManager.selectedRange = _selectedRange
                layoutManager.setNeedsLayoutLineSelection()
                selectionOverlayController.selectionDidChange()
                if let location = _selectedRange?.location {
                    // `<`/`>` are comparison operators as often as generics; matching them would
                    // emphasize unrelated characters.
                    bracketMatchingController.characterPairs = (bracketHighlightPairs ?? characterPairs).filter {
                        ($0 as? BasicCharacterPair)?.kind != .genericAngle
                    }
                    bracketMatchingController.emphasisStyle = bracketPairEmphasis
                    bracketMatchingController.emphasizePairs(at: location)
                } else {
                    bracketMatchingController.clearEmphasis()
                }
                occurrenceHighlightController.selectionDidChange(
                    selectedRange: _selectedRange,
                    isMultiCaret: isMultiCursorActive
                )
                scopeHighlightController.selectionDidChange(
                    selectedRange: _selectedRange,
                    isMultiCaret: isMultiCursorActive
                )
                updateFocusModeIfNeeded()
                // The caret overlay and the current-line bar do not need a viewport walk, so draw
                // them now. `setNeedsLayout()` is still required: `layoutSubviews` delivers the
                // deferred selection notifications, and it only walks the viewport when the
                // layout manager itself needs layout.
                layoutManager.layoutLineSelectionIfNeeded()
                setNeedsLayout()
            }
        }
    }
    var canBecomeFirstResponder: Bool {
        true
    }
    weak var gutterParentView: EditorView? {
        get {
            layoutManager.gutterParentView
        }
        set {
            layoutManager.gutterParentView = newValue
            updateSelectionOverlayPresentationHost()
        }
    }
    var scrollViewSafeAreaInsets: NSEdgeInsets = .zero {
        didSet {
            if scrollViewSafeAreaInsets != oldValue {
                layoutManager.safeAreaInsets = scrollViewSafeAreaInsets
            }
        }
    }
    var gutterContainerView: EditorView {
        layoutManager.gutterContainerView
    }
    var isFileBacked: Bool {
        stringView.isFileBacked
    }
    var documentLength: Int {
        stringView.length
    }
    /// Host-supplied colours painted over the tree-sitter ones (see `TextView.setSemanticHighlights`).
    let semanticHighlights = SemanticHighlightStore()
    private(set) var stringView = StringView() {
        didSet {
            if stringView !== oldValue {
                caretRectService.stringView = stringView
                lineManager.stringView = stringView
                lineControllerFactory.stringView = stringView
                lineControllerStorage.stringView = stringView
                layoutManager.stringView = stringView
                indentController.stringView = stringView
                lineMovementController.stringView = stringView
                customTokenizer.stringView = stringView
                foldingModel.stringView = stringView
                focusModeController.stringView = stringView
                occurrenceHighlightController.stringView = stringView
                bracketMatchingController.stringView = stringView
            }
        }
    }
    private(set) var lineManager: LineManager {
        didSet {
            if lineManager !== oldValue {
                indentController.lineManager = lineManager
                lineMovementController.lineManager = lineManager
                gutterWidthService.lineManager = lineManager
                contentSizeService.lineManager = lineManager
                caretRectService.lineManager = lineManager
                selectionRectService.lineManager = lineManager
                highlightService.lineManager = lineManager
                customTokenizer.lineManager = lineManager
                foldingModel.lineManager = lineManager
                codeFoldingManager.scheduleUpdate(full: true)
                focusModeController.lineManager = lineManager
            }
        }
    }
    var viewHierarchyContainsCaret: Bool {
        selectionOverlayController.isEnabled && isEditing
    }

    func setSelectionOverlayEnabled(_ enabled: Bool) {
        selectionOverlayController.isEnabled = enabled
        if enabled {
            selectionOverlayController.updateLayout()
        }
    }

    func enableSelectionCursorBlinks() {
        selectionOverlayController.enableCursorBlinks()
    }
    var lineEndings: LineEnding = .lf
    var defaultLineEndings: LineEnding = .lf
    private(set) var isRestoringPreviouslyDeletedText = false
    /// Whether the change being asked about is a character the user typed. Pasted text, text an input
    /// method is still composing and a host's own edits are not: they go in as they are, without
    /// closing a pair, skipping a closer or closing a tag.
    private(set) var isInsertingTypedText = false
    /// The carets the last keystroke at several carets left behind. The next one joins its undo step
    /// only if the carets are still there.
    private var caretsAfterMultiCaretTyping: SelectionSet?

    // MARK: - Private
    var languageMode: InternalLanguageMode = PlainTextInternalLanguageMode() {
        didSet {
            if languageMode !== oldValue {
                indentController.languageMode = languageMode
                if let treeSitterLanguageMode = languageMode as? TreeSitterInternalLanguageMode {
                    treeSitterLanguageMode.delegate = self
                    treeSitterFoldingProvider.languageMode = treeSitterLanguageMode
                    codeFoldingManager.treeSitterFoldingProvider = treeSitterFoldingProvider
                    codeFoldingManager.setProviders(primary: treeSitterFoldingProvider)
                    treeSitterFoldingProvider.invalidate()
                    codeFoldingManager.scheduleUpdate(full: true)
                    methodSeparatorController.languageMode = treeSitterLanguageMode
                } else {
                    codeFoldingManager.treeSitterFoldingProvider = nil
                    codeFoldingManager.setProviders(primary: nil)
                    methodSeparatorController.languageMode = nil
                }
                methodSeparatorController.recompute()
            }
        }
    }
    /// Bumped on every ``setState`` / ``setLanguageMode`` so a stale deferred parse cannot
    /// invalidate highlighting or notify after the view has moved on to a newer document.
    /// Readable module-wide so the minimap can negative-cache a "no syntax yet" answer without
    /// re-querying every frame.
    private(set) var syntaxParseGeneration = 0
    private var syntaxParsePolicy: SyntaxParsePolicy = .eager
    private var lastReplaceEditRange = NSRange(location: 0, length: 0)
    private var lastReplaceNewString = ""
    private var hasNotifiedSyntaxParse = false
    /// Rows edited since the last successful background parse. Recoloring only these, plus the
    /// rows tree-sitter reports, keeps a finished parse from re-extracting every visible Metal glyph.
    private var rowsEditedSinceSyntaxParse = Set<Int>()
    /// A line was inserted or removed since the last parse, so row numbers recorded before it
    /// are stale. The next parse recolors every visible line and rescans all separators.
    private var rowsShiftedSinceSyntaxParse = false

    /// Bumped when the minimap's cached rows can't be trusted line by line (a document swap, an
    /// edit made outside `replaceText`, a parse without a tree diff), so it drops every row.
    private(set) var minimapDocumentEpoch: UInt64 = 0
    /// Lines whose minimap row is stale since the minimap last drew. Previously every keystroke,
    /// and again every parse after it, flushed the whole minimap cache and re-queried tree-sitter
    /// for every visible minimap row on the main thread (~18% of main-thread time while typing).
    private var minimapDirtyLineIDs = Set<DocumentLineNodeID>()
    /// `stringView.contentGeneration` as of the last change the dirty set accounts for.
    private var minimapKnownContentGeneration: UInt64?

    /// Lines to recolour in the minimap, cleared on read. Bumps ``minimapDocumentEpoch`` first if
    /// the text changed in a way the dirty set doesn't cover.
    func takeMinimapDirtyLineIDs() -> Set<DocumentLineNodeID> {
        let generation = stringView.contentGeneration
        if generation != minimapKnownContentGeneration {
            invalidateAllMinimapRows()
            minimapKnownContentGeneration = generation
        }
        defer { minimapDirtyLineIDs.removeAll(keepingCapacity: true) }
        return minimapDirtyLineIDs
    }

    private func invalidateAllMinimapRows() {
        minimapDocumentEpoch &+= 1
        minimapDirtyLineIDs.removeAll(keepingCapacity: true)
    }

    /// Window last handed to ``startViewportParse``. Prevents layout + `contentOffset` from
    /// cancelling the same in-flight expansion by starting it twice.
    private var inFlightViewportParseRange: NSRange?
    private let lineControllerFactory: LineControllerFactory
    private let lineControllerStorage: LineControllerStorage
    var lineControllerCount: Int { lineControllerStorage.numberOfLineControllers }

    /// The current-line bar's frame, in content coordinates.
    var lineSelectionRectForTesting: CGRect? { layoutManager.lineSelectionRectForTesting }

    func lineControllerHasInlayHintsForTesting(atRow row: Int) -> Bool {
        let line = lineManager.line(atRow: row)
        return !lineControllerStorage.getOrCreateLineController(for: line).inlayHints.isEmpty
    }
    func displayedForegroundColor(at location: Int) -> NSColor? {
        guard let line = lineManager.line(containingCharacterAt: location) else { return nil }
        return lineControllerStorage.getOrCreateLineController(for: line)
            .displayedForegroundColor(at: location - line.location)
    }

    func displayedFont(at location: Int) -> NSFont? {
        guard let line = lineManager.line(containingCharacterAt: location) else { return nil }
        return lineControllerStorage.getOrCreateLineController(for: line)
            .displayedFont(at: location - line.location)
    }

    func displayedLineHeight(at location: Int) -> CGFloat {
        guard let line = lineManager.line(containingCharacterAt: location) else { return 0 }
        return lineControllerStorage.getOrCreateLineController(for: line).lineHeight
    }

    var selectionRectsForTesting: [TextSelectionRect] { selectionOverlayController.selectionRects }
    var selectionHostGeometryForTesting: (frame: CGRect, bounds: CGRect) { selectionOverlayController.hostGeometryForTesting }
    /// Test hook — fold regions (line ranges) and method separator rows the editor currently has.
    var foldLineRangesForTesting: [ClosedRange<Int>] { foldingModel.regions.map(\.lineRange) }
    /// The fold regions as the header row each starts at and whether it is collapsed.
    var foldRegionStates: [(headerRow: Int, isCollapsed: Bool)] {
        foldingModel.regions.map { ($0.lineRange.lowerBound, $0.isCollapsed) }
    }
    /// Collapses or expands the regions whose header line is at a given row, as one change: the
    /// fold observers hear it once. Rows with no region are ignored.
    func setFoldRegionStates(_ collapsedByHeaderRow: [Int: Bool]) {
        foldingModel.runBatchFoldingOperation {
            for region in foldingModel.regions {
                guard let collapsed = collapsedByHeaderRow[region.lineRange.lowerBound],
                      region.isCollapsed != collapsed else { continue }
                foldingModel.setExpanded(region, expanded: !collapsed)
            }
        }
    }
    var methodSeparatorRowsForTesting: [Int] { methodSeparatorController.separatorRows }
    var lineBackgroundFillsForTesting: [LineBackgroundFill] { layoutManager.lineBackgroundFillsForTesting }
    var collapsedFoldLineRangesForTesting: [ClosedRange<Int>] {
        foldingModel.regions.filter(\.isCollapsed).map(\.lineRange)
    }
    func updateFoldsForTesting() async { await codeFoldingManager.updateSynchronously() }
    /// Test hook — the hover-preview content of the fold whose header is at `row`.
    func foldPreviewContentForTesting(headerRow row: Int, maximumLines: Int = 20) -> FoldPreviewContent? {
        guard let region = foldingModel.regions.first(where: { $0.lineRange.lowerBound == row }) else {
            return nil
        }
        return foldPreviewContent(for: region, maximumLines: maximumLines)
    }
    /// Test hook — rows of the lines laid out for the current viewport, ascending.
    var visibleRowsForTesting: [Int] {
        layoutManager.visibleLineIDsForTesting.compactMap { lineControllerStorage[$0]?.line.index }.sorted()
    }
    /// Test hook — the attributed string and height a line is currently displayed with, or nil
    /// when the row has no `LineController`.
    func displayedLineForTesting(row: Int) -> (string: NSAttributedString, height: CGFloat)? {
        guard row >= 0, row < lineManager.lineCount,
              let controller = lineControllerStorage[lineManager.lineID(atRow: row)],
              let attributedString = controller.attributedString else {
            return nil
        }
        return (NSAttributedString(attributedString: attributedString), controller.lineHeight)
    }
    private let layoutManager: LayoutManager
    let timedUndoManager = TimedUndoManager()
    private let indentController: IndentController
    private let lineMovementController: LineMovementController
    private let pageGuideController = PageGuideController()
    private let gutterWidthService: GutterWidthService
    private let contentSizeService: ContentSizeService
    private let caretRectService: CaretRectService
    private let selectionRectService: SelectionRectService
    private var selectionOverlayController: SelectionOverlayController!
    private let bracketMatchingController: BracketMatchingController
    private let diagnosticEmphasisController = DiagnosticEmphasisController()
    let multiSelectionController = MultiSelectionController()
    var allowsSyntaxSelectionMove: ((NSRange, NSRange) -> Bool)?
    let semanticSelectionController = SemanticSelectionController()
    private var isApplyingMultipleSelectionUpdate = false
    private var snippetSession: SnippetSession?
    private var isApplyingSnippetSelection = false
    let blockSelectionController = BlockSelectionController()
    private var isApplyingBlockSelectionUpdate = false
    /// Set for the duration of a multi-caret batch operation that goes through
    /// `IndentControllerDelegate` (currently `insertLineBreakAtAllSelections()`), so the delegate
    /// callback can tell `replaceText` what the whole caret set should roll back to on undo,
    /// instead of the single range it would otherwise infer from `selection`.
    private var pendingMultiSelectionUndoRestore: (ranges: [NSRange], primaryIndex: Int)?
    /// While set, `addUndoOperation` collects inverses here instead of registering one action per edit.
    var coalescedUndo: CoalescedUndoRecord?
    /// A line-structure relayout requested while a multi-site edit runs; done once when it ends.
    var structureRelayoutDeferred = false
    /// A parse restart requested while a multi-site edit runs; done once when it ends.
    private var syntaxParseRestartDeferred = false
    /// Horizontal goal of each caret after the last Page Up/Down, keyed by where it landed.
    var pageGoalX: [Int: CGFloat] = [:]
    private let highlightService: HighlightService
    let foldingModel: FoldingModel
    let codeFoldingManager: CodeFoldingManager
    private let focusModeController: FocusModeController
    private let treeSitterFoldingProvider = TreeSitterFoldingProvider()
    private let foldPreviewController = FoldPreviewController()
    /// Seconds the pointer rests on a collapsed fold's chip before its preview opens.
    var foldPreviewDelay: TimeInterval {
        get { foldPreviewController.hoverDelay }
        set { foldPreviewController.hoverDelay = newValue }
    }
    let methodSeparatorController = MethodSeparatorController()
    /// Called when rows moved, text changed or a parse finished, so sticky lines drop what they cached.
    var onStickyLinesInvalidated: (() -> Void)?
    /// Called after the fold regions or what is collapsed changed (a scan landed, a fold was toggled).
    var onFoldsChanged: (() -> Void)?
    var isFoldScanPending: Bool { codeFoldingManager.hasPendingScan }
    let occurrenceHighlightController: OccurrenceHighlightController
    let scopeHighlightController = ScopeHighlightController()
    /// Marks the block the caret is in along the fold ribbon. Needs line folding on, since the
    /// blocks are the fold regions.
    var highlightsCurrentScope: Bool {
        get { scopeHighlightController.isEnabled }
        set { scopeHighlightController.isEnabled = newValue }
    }
    /// Resolved per-language behaviour. Pushed from ``TextView`` whenever the identifier or
    /// registry changes; drives method separators and occurrence highlighting.
    var languageConfiguration: LanguageConfiguration? {
        didSet {
            onStickyLinesInvalidated?()
            methodSeparatorController.configuration = languageConfiguration
            occurrenceHighlightController.configuration = languageConfiguration
            methodSeparatorController.recompute()
            occurrenceHighlightController.selectionDidChange(
                selectedRange: selectedRanges.first,
                isMultiCaret: isMultiCursorActive
            )
        }
    }
    /// Vertical guides at each indentation level of the visible lines.
    var showIndentGuides: Bool {
        get { layoutManager.showIndentGuides }
        set {
            layoutManager.showIndentGuides = newValue
            refreshIndentGuides()
        }
    }

    func refreshIndentGuides() {
        let columns = max(pageGuideController.column, 1)
        layoutManager.configureIndentGuides(tabWidth: indentStrategy.tabLength,
                                            characterWidth: pageGuideController.columnOffset / CGFloat(columns),
                                            color: theme.pageGuideHairlineColor.withAlphaComponent(pageGuideHairlineOpacity))
    }

    var showMethodSeparators: Bool {
        get {
            layoutManager.showMethodSeparators
        }
        set {
            layoutManager.showMethodSeparators = newValue
            methodSeparatorController.isEnabled = newValue
        }
    }
    var highlightsOccurrencesOfSelection: Bool {
        get {
            occurrenceHighlightController.isEnabled
        }
        set {
            occurrenceHighlightController.isEnabled = newValue
            if newValue {
                occurrenceHighlightController.selectionDidChange(
                    selectedRange: selectedRanges.first,
                    isMultiCaret: isMultiCursorActive
                )
            }
        }
    }
    private let invisibleCharacterConfiguration = InvisibleCharacterConfiguration()
    var imeMarkedRange: NSRange? {
        get {
            layoutManager.markedRange
        }
        set {
            layoutManager.markedRange = newValue
            timedUndoManager.isComposing = newValue != nil
            if newValue == nil {
                multiCaretMarkedRanges = nil
            }
        }
    }
    /// The marked text at every caret, in document order, while an input method composes with
    /// several carets. `imeMarkedRange` is the primary caret's.
    var multiCaretMarkedRanges: [NSRange]?
    /// The edit being made is the input method's own, which sets the marked range itself.
    private var isApplyingMarkedText = false
    private var floatingCaretView: FloatingCaretView?
    private var insertionPointColorBeforeFloatingBegan: NSColor = .label
    private var maximumLeadingCharacterPairComponentLength = 0
    private var hasPendingFullLayout = false
    private let editMenuController = EditMenuController()
    private var notifyDelegateAboutSelectionChangeInLayoutSubviews = false
    private var hasDeletedTextWithPendingLayoutSubviews = false
    private var cancellables: [AnyCancellable] = []
    var selectionAnchor: Int?
    /// What a mouse drag extends the selection by: set by the click that started it.
    enum DragGranularity {
        case character
        /// The word or paragraph the click selected, which the drag keeps.
        case word(NSRange)
        case paragraph(NSRange)
    }
    var dragGranularity = DragGranularity.character
    var isMouseSelecting = false
    var dragAutoscrollTimer: Timer?
    /// An Option-click's point, held until `mouseDragged`/`mouseUp` resolve whether it was a
    /// click (add a caret) or a drag (start a block/column selection). See
    /// `TextInputView+MouseKeyboard.swift`.
    var pendingOptionClickPoint: CGPoint?
    /// A plain click on a line number, held until `mouseUp` so a drag from the gutter still
    /// selects lines as before.
    var pendingGutterClick: (point: CGPoint, click: GutterLineClick)?
    /// Mouse-down landed inside the selection. A drag starts a text drag; a click places the caret.
    var pendingTextDragOrigin: CGPoint?
    var dragSourceRange: NSRange?
    var didRegisterTextDrag = false
    /// Active keystroke → action bindings. Set from ``TextView/keymap``.
    var keymap: Keymap = .default_ {
        didSet { keymapDispatcher.reset() }
    }
    /// Resolves key events against ``keymap``, including two-step chords (e.g. ⌘K ⌘D).
    var keymapDispatcher = KeymapDispatcher()
    /// Called when a bound key's action was declined by the core, the delegate and the built-in
    /// fallback. The key is swallowed all the same (so it never becomes text); this is how anyone
    /// can tell it happened. See ``TextView/onUnhandledKeymapAction``.
    var onUnhandledKeymapAction: ((EditorActionID) -> Void)?
    /// Called when Escape was not consumed by block selection, extra carets or snippets.
    /// Return `true` to consume it. See ``TextView/onUnhandledEscape``.
    var onUnhandledEscape: (() -> Bool)?
    /// Detects a double tap of bare Shift for Search Everywhere.
    var doubleShiftDetector = DoubleModifierDetector()
    /// Whether a double-tap of bare Shift opens Quick Open. Hosts with a dedicated key for
    /// it turn this off so Shift+Shift stops firing while typing capitals.
    var doubleShiftOpensQuickOpen = true

    // MARK: - Lifecycle
    init(theme: Theme) {
        self.theme = theme
        lineManager = LineManager(stringView: stringView)
        highlightService = HighlightService(lineManager: lineManager)
        occurrenceHighlightController = OccurrenceHighlightController(stringView: stringView, theme: theme)
        bracketMatchingController = BracketMatchingController(stringView: stringView)
        lineControllerFactory = LineControllerFactory(stringView: stringView,
                                                      highlightService: highlightService,
                                                      invisibleCharacterConfiguration: invisibleCharacterConfiguration)
        lineControllerStorage = LineControllerStorage(stringView: stringView, lineControllerFactory: lineControllerFactory)
        gutterWidthService = GutterWidthService(lineManager: lineManager)
        contentSizeService = ContentSizeService(lineManager: lineManager,
                                                lineControllerStorage: lineControllerStorage,
                                                gutterWidthService: gutterWidthService,
                                                invisibleCharacterConfiguration: invisibleCharacterConfiguration)
        caretRectService = CaretRectService(stringView: stringView,
                                            lineManager: lineManager,
                                            lineControllerStorage: lineControllerStorage,
                                            gutterWidthService: gutterWidthService)
        selectionRectService = SelectionRectService(lineManager: lineManager,
                                                    contentSizeService: contentSizeService,
                                                    gutterWidthService: gutterWidthService,
                                                    caretRectService: caretRectService)
        foldingModel = FoldingModel(lineManager: lineManager,
                                    stringView: stringView,
                                    lineControllerStorage: lineControllerStorage,
                                    contentSizeService: contentSizeService)
        codeFoldingManager = CodeFoldingManager(foldingModel: foldingModel)
        codeFoldingManager.setProviders(primary: nil)
        focusModeController = FocusModeController(lineManager: lineManager, stringView: stringView)
        layoutManager = LayoutManager(lineManager: lineManager,
                                      languageMode: languageMode,
                                      stringView: stringView,
                                      lineControllerStorage: lineControllerStorage,
                                      contentSizeService: contentSizeService,
                                      gutterWidthService: gutterWidthService,
                                      caretRectService: caretRectService,
                                      selectionRectService: selectionRectService,
                                      highlightService: highlightService,
                                      invisibleCharacterConfiguration: invisibleCharacterConfiguration)
        indentController = IndentController(stringView: stringView,
                                            lineManager: lineManager,
                                            languageMode: languageMode,
                                            indentStrategy: indentStrategy,
                                            indentFont: theme.font)
        lineMovementController = LineMovementController(lineManager: lineManager,
                                                        stringView: stringView,
                                                        lineControllerStorage: lineControllerStorage)
        super.init(frame: .zero)
        emphasisManager.highlightService = highlightService
        emphasisManager.onEmphasesChanged = { [weak self] in
            guard let self else {
                return
            }
            self.layoutManager.setNeedsLayout()
            self.setNeedsLayout()
        }
        emphasisManager.onSelectInDocument = { [weak self] range in
            self?.selection = range
        }
        bracketMatchingController.emphasisManager = emphasisManager
        bracketMatchingController.isStructural = { [weak self] in self?.isStructuralBracket(at: $0) ?? true }
        diagnosticEmphasisController.emphasisManager = emphasisManager
        occurrenceHighlightController.emphasisManager = emphasisManager
        occurrenceHighlightController.tokenizer = tokenizer
        scopeHighlightController.apply = { [weak self] rows in
            self?.layoutManager.scopeHighlightRows = rows
        }
        scopeHighlightController.regionsProvider = { [weak self] in
            self?.foldingModel.regions ?? []
        }
        scopeHighlightController.rowProvider = { [weak self] location in
            self?.lineManager.row(containingCharacterAt: location)
        }
        methodSeparatorController.onRowsChanged = { [weak self] rows in
            guard let self else { return }
            self.layoutManager.setMethodSeparatorRows(rows)
            self.layoutManager.setNeedsLayout()
            self.setNeedsLayout()
        }
        layoutManager.foldingModel = foldingModel
        layoutManager.codeFoldingManager = codeFoldingManager
        layoutManager.focusModeController = focusModeController
        focusModeController.blockRangeProvider = { [weak self] location in
            self?.focusBlockRange(at: location)
        }
        lineMovementController.foldingModel = foldingModel
        caretRectService.foldingModel = foldingModel
        caretRectService.lineHeightMultiplier = lineHeightMultiplier
        caretRectService.usesFullLineHeightCaret = usesFullLineHeightCaret
        customTokenizer.foldingModel = foldingModel
        foldPreviewController.textInputView = self
        selectionOverlayController = SelectionOverlayController(textInputView: self,
                                                                caretRectService: caretRectService,
                                                                selectionRectService: selectionRectService)
        selectionOverlayController.install()
        applyThemeToChildren()
        indentController.delegate = self
        lineControllerStorage.delegate = self
        gutterWidthService.gutterLeadingPadding = gutterLeadingPadding
        gutterWidthService.gutterTrailingPadding = gutterTrailingPadding
        gutterWidthService.gutterMinimumCharacterCount = gutterMinimumCharacterCount
        layoutManager.delegate = self
        layoutManager.textInputView = self
        layoutManager.metalCanvasView = metalCanvasView
        layoutManager.pageGuideView = pageGuideController.guideView
        metalCanvasView.onRenderingFailure = { [weak self] in
            self?.handleMetalRenderingFailure()
        }
        setupMetalRenderer()
        editMenuController.delegate = self
        setupContentSizeObserver()
        setupGutterWidthObserver()
        setupFoldingObserver()
    }

    /// False while a covering overlay (Settings, a page over the editor) owns the keyboard, so Tab
    /// cannot land in this view.
    var participatesInKeyViewLoop = true

    override var acceptsFirstResponder: Bool {
        participatesInKeyViewLoop
    }

    /// `NSTextView` accepts the first click on an inactive window so the editor focuses
    /// without requiring a second click. Default `NSView` behavior would only activate
    /// the window and drop the event.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func becomeFirstResponder() -> Bool {
        if canBecomeFirstResponder {
            delegate?.textInputViewWillBeginEditing(self)
        }
        let didBecomeFirstResponder = super.becomeFirstResponder()
        if didBecomeFirstResponder {
            NSTextInputContext.current?.activate()
            delegate?.textInputViewDidBeginEditing(self)
        } else {
            // This is called in the case where:
            // 1. The view is the first responder.
            // 2. A view is presented modally on top of the editor.
            // 3. The modally presented view is dismissed.
            // 4. The responder chain attempts to make the text view first responder again but super.becomeFirstResponder() returns false.
            delegate?.textInputViewDidCancelBeginEditing(self)
        }
        return didBecomeFirstResponder
    }

    override func resignFirstResponder() -> Bool {
        NSTextInputContext.current?.deactivate()
        let didResignFirstResponder = super.resignFirstResponder()
        if didResignFirstResponder {
            delegate?.textInputViewDidEndEditing(self)
        }
        return didResignFirstResponder
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        hasDeletedTextWithPendingLayoutSubviews = false
        // Metal consumes the page-guide geometry during the viewport layout below.
        layoutManager.pageGuideColumnOffset = pageGuideController.columnOffset
        layoutPageGuideIfNeeded()
        layoutManager.layoutIfNeeded()
        layoutManager.layoutLineSelectionIfNeeded()
        layoutMetalCanvasIfNeeded()
        updateSelectionOverlayPresentationHost()
        selectionOverlayController.updateLayout()
        // Defer selection notifications out of layout — hosts (SwiftUI) writing state
        // from these callbacks during AppKit layout abort with Update Constraints in Window.
        let shouldNotifyDelegate = notifyDelegateAboutSelectionChangeInLayoutSubviews
        notifyDelegateAboutSelectionChangeInLayoutSubviews = false
        if shouldNotifyDelegate {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.textInputViewDidChangeSelection(self)
            }
        }
    }

    @objc func copy(_ sender: Any?) {
        if hasOnlyCarets {
            copyCaretLines()
        } else if multiSelectionController.hasMultipleSelections {
            copyAllSelections()
        } else if let selectedTextRange = selectedTextRange, let text = text(in: selectedTextRange) {
            EditorPasteboard.general.string = text
        }
    }

    @objc func paste(_ sender: Any?) {
        guard let string = EditorPasteboard.general.string else {
            return
        }
        if EditorPasteboard.general.isLineCopy, hasOnlyCarets, string.hasSuffix("\n") || string.hasSuffix("\r") {
            pasteLines(string, pieces: EditorPasteboard.general.pieces)
            return
        }
        if multiSelectionController.hasMultipleSelections {
            let selections = multiSelectionController.selections
            if let pieces = EditorPasteboard.general.pieces {
                if pieces.count == selections.count {
                    insertDistributedTextAtAllSelections(pieces.map(prepareTextForInsertion))
                } else {
                    insertTextAtAllSelections(prepareTextForInsertion(string))
                }
                return
            }
            var clipboardLines = prepareTextForInsertion(string).components(separatedBy: lineEndings.symbol)
            if clipboardLines.count == selections.count + 1, clipboardLines.last?.isEmpty == true {
                // Whole lines copied elsewhere end with a line break that is not a line of its own.
                clipboardLines.removeLast()
            }
            if clipboardLines.count == selections.count {
                // Clipboard has exactly one line per caret — likely a block-copy. Distribute one
                // line per caret in top-to-bottom order rather than pasting the whole clipboard
                // at every site, so block-copy -> block-paste round-trips.
                insertDistributedTextAtAllSelections(clipboardLines)
            } else {
                insertTextAtAllSelections(prepareTextForInsertion(string))
            }
            return
        }
        if let selectedTextRange = selectedTextRange {
            var preparedText = prepareTextForInsertion(string)
            if reindentsPastedText, let selection = selection, let indent = reindentTarget(forPasteAt: selection.location) {
                let next = stringView.substring(in: NSRange(location: selection.upperBound,
                                                            length: min(1, stringView.length - selection.upperBound))) ?? ""
                preparedText = PasteReindenter.reindent(preparedText, targetIndent: indent,
                                                        tabWidth: indentStrategy.tabLength, lineBreak: lineEndings.symbol,
                                                        isFollowedByText: !next.isEmpty && !Self.containsLineBreak(next))
            }
            replaceAsOwnUndoStep((selectedTextRange as? IndexedRange)?.range ?? NSRange(location: 0, length: 0), withText: preparedText)
        }
    }

    /// Like ``replace(_:withText:)``, but undone on its own: neither the typing before it nor the typing after
    /// it belongs to the same step.
    func replaceAsOwnUndoStep(_ range: NSRange, withText text: String) {
        timedUndoManager.endUndoGrouping()
        replace(IndexedRange(range), withText: text)
        timedUndoManager.endUndoGrouping()
    }

    /// Re-indent multi-line pastes to the caret's line (off by default; Umbra turns it on).
    var reindentsPastedText = false

    /// The indentation to give a pasted block when everything before `location` on its line is whitespace and
    /// the position is not inside a string or comment; `nil` otherwise.
    private func reindentTarget(forPasteAt location: Int) -> String? {
        guard let position = lineManager.linePosition(at: location), position.column <= 512 else { return nil }
        let prefixRange = NSRange(location: location - position.column, length: position.column)
        guard let prefix = stringView.substring(in: prefixRange),
              prefix.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        let nodes = languageMode.enclosingSyntaxNodes(at: position)
        if nodes.contains(where: { $0.type.contains("string") || $0.type.contains("comment") }) { return nil }
        return prefix
    }

    @objc func cut(_ sender: Any?) {
        if hasOnlyCarets {
            cutCaretLines()
        } else if multiSelectionController.hasMultipleSelections {
            copyAllSelections()
            insertTextAtAllSelections("")
        } else if let selection, let text = text(in: selection) {
            EditorPasteboard.general.string = text
            replaceAsOwnUndoStep(selection, withText: "")
        }
    }

    /// The text of every selected range, in top-to-bottom document order, joined by the
    /// document's line-ending symbol — used by multi-caret/block copy and cut.
    private func copyAllSelections() {
        EditorPasteboard.general.setPieces(multiSelectionController.selections.map { text(in: $0) ?? "" },
                                           separator: lineEndings.symbol)
    }

    @objc override func selectAll(_ sender: Any?) {
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        selection = NSRange(location: 0, length: stringView.length)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(copy(_:)) {
            // A caret alone copies its line.
            return selectedTextRange != nil
        } else if action == #selector(cut(_:)) {
            guard delegate?.textInputViewIsEditable(self) ?? true else {
                return false
            }
            return isEditing && selectedTextRange != nil
        } else if action == #selector(paste(_:)) {
            let isEditable = delegate?.textInputViewIsEditable(self) ?? true
            return isEditing && isEditable && EditorPasteboard.general.hasStrings
        } else if action == #selector(selectAll(_:)) {
            return true
        } else {
            return super.canPerformAction(action, withSender: sender)
        }
    }

    func linePosition(at location: Int) -> LinePosition? {
        lineManager.linePosition(at: location)
    }

    var isSyntaxTreeReady: Bool {
        languageMode.isSyntaxTreeReady
    }

    func cancelSyntaxParse() {
        languageMode.cancelParse()
    }

    // MARK: - Minimap content source

    /// Tree-sitter captures for an arbitrary byte range, or `[]` when there is no tree-sitter
    /// language mode. Used by the minimap to color its bars without going through
    /// `LineController`/Core Text.
    func minimapCaptures(inByteRange range: ByteRange) -> [TreeSitterCapture] {
        (languageMode as? TreeSitterInternalLanguageMode)?.captures(in: range) ?? []
    }

    /// Whether syntax colors can be produced for `range` right now.
    func minimapSyntaxAvailability(forUTF16Range range: NSRange) -> MinimapSyntaxAvailability {
        guard let treeSitterMode = languageMode as? TreeSitterInternalLanguageMode else {
            return .unavailable
        }
        guard treeSitterMode.isSyntaxTreeReady else {
            return .pending
        }
        return treeSitterMode.parsedRangeContains(range) ? .ready : .pending
    }

    /// Whether a line is currently hidden inside a collapsed fold. The minimap skips these so
    /// its rows line up with what the editor shows.
    func isLineHidden(_ lineID: DocumentLineNodeID) -> Bool {
        foldingModel.isLineHidden(lineID)
    }

    /// The smallest span of `new` that differs from `old`, with the matching span of `old`; nil when the texts
    /// are equal. Compares UTF-16 units in windows from both ends (neither document is copied whole) and never
    /// splits a surrogate pair.
    static func differingSpan(from old: StringView, to new: StringView) -> (old: NSRange, new: NSRange)? {
        let oldLength = old.length, newLength = new.length
        let window = 4096
        func units(_ view: StringView, _ location: Int, _ count: Int) -> [UInt16]? {
            guard count > 0 else { return [] }
            guard let result = view.bytes(in: ByteRange(utf16Range: NSRange(location: location, length: count))) else { return nil }
            return Array(UnsafeBufferPointer(start: UnsafeRawPointer(result.bytes).assumingMemoryBound(to: UInt16.self), count: count))
        }
        let limit = min(oldLength, newLength)
        var prefix = 0
        while prefix < limit {
            let count = min(window, limit - prefix)
            guard let a = units(old, prefix, count), let b = units(new, prefix, count), a.count == count, b.count == count else { return (NSRange(location: 0, length: oldLength), NSRange(location: 0, length: newLength)) }
            if a == b { prefix += count; continue }
            var i = 0
            while a[i] == b[i] { i += 1 }
            prefix += i
            break
        }
        if prefix == oldLength, prefix == newLength { return nil }
        // Keep a surrogate pair whole: do not start the span between its two halves.
        if prefix > 0, prefix < limit, let unit = units(old, prefix - 1, 1)?.first, UTF16.isLeadSurrogate(unit) {
            prefix -= 1
        }
        var suffix = 0
        let suffixLimit = limit - prefix
        while suffix < suffixLimit {
            let count = min(window, suffixLimit - suffix)
            guard let a = units(old, oldLength - suffix - count, count), let b = units(new, newLength - suffix - count, count),
                  a.count == count, b.count == count else { suffix = 0; break }
            if a == b { suffix += count; continue }
            var i = 0
            while a[count - 1 - i] == b[count - 1 - i] { i += 1 }
            suffix += i
            break
        }
        // ... and do not end it between the halves either.
        if suffix > 0, oldLength - suffix > 0, let unit = units(old, oldLength - suffix, 1)?.first, UTF16.isTrailSurrogate(unit) {
            suffix -= 1
        }
        return (NSRange(location: prefix, length: oldLength - prefix - suffix),
                NSRange(location: prefix, length: newLength - prefix - suffix))
    }

    /// Drops what refers to places in text that is about to be replaced as a whole.
    private func forgetPositionsInReplacedText() {
        endComposition()
        snippetSession = nil
        multiSelectionController.clearHistory()
    }

    func setState(_ state: TextViewState, addUndoAction: Bool = false) {
        if !inlayHints.isEmpty { inlayHints = [] }
        if !supplementaryInlayHints.isEmpty { supplementaryInlayHints = [] }
        if layoutManager.hasLineMarkers { lineMarkers = [] }
        if layoutManager.hasLineBackgrounds { layoutManager.lineBackgrounds = [] }
        layoutManager.clearGutterAnnotations()
        layoutManager.clearGutterChanges()
        forgetPositionsInReplacedText()
        syntaxParseGeneration += 1
        let parseGeneration = syntaxParseGeneration
        syntaxParsePolicy = state.parsePolicy
        hasNotifiedSyntaxParse = false
        inFlightViewportParseRange = nil
        languageMode.cancelParse()
        if addUndoAction {
            // Only the span that differs is kept for undo, found by comparing the two documents in windows
            // (neither is copied whole).
            let oldView = stringView
            let diff = Self.differingSpan(from: oldView, to: state.stringView)
            let oldSpan = diff.map { oldView.substring(in: $0.old) ?? "" }
            stringView = state.stringView
            theme = state.theme
            languageMode = state.languageMode
            lineControllerStorage.removeAllLineControllers()
            lineManager = state.lineManager
            lineManager.estimatedLineHeight = estimatedLineHeight
            layoutManager.languageMode = state.languageMode
            layoutManager.lineManager = state.lineManager
            contentSizeService.invalidateContentSize()
            gutterWidthService.invalidateLineNumberWidth()
            if let diff, let oldSpan {
                timedUndoManager.performUndoStep {
                    addUndoOperation(replacing: diff.new, withText: oldSpan)
                }
            }
        } else {
            stringView = state.stringView
            theme = state.theme
            languageMode = state.languageMode
            lineControllerStorage.removeAllLineControllers()
            lineManager = state.lineManager
            lineManager.estimatedLineHeight = estimatedLineHeight
            layoutManager.languageMode = state.languageMode
            layoutManager.lineManager = state.lineManager
            contentSizeService.invalidateContentSize()
            gutterWidthService.invalidateLineNumberWidth()
            timedUndoManager.removeAllActions()
        }
        lineEndings = state.detectedLineEndings ?? defaultLineEndings
        if let oldSelectedRange = selection {
            selection = safeSelectionRange(from: oldSelectedRange)
        }
        // The text was replaced wholesale: drop the previous document's occurrence
        // highlights and recompute. No selection change fires when the caret is unchanged,
        // so without this the old ranges would stay painted over the new document.
        occurrenceHighlightController.documentDidChange(selectedRange: selection, isMultiCaret: isMultiCursorActive)
        if window != nil {
            performFullLayout()
        } else {
            hasPendingFullLayout = true
        }
        startDeferredParseIfNeeded(for: state, generation: parseGeneration)
    }

    func makeCapturedState() -> TextViewState {
        TextViewState(
            transferringStringView: stringView,
            lineManager: lineManager,
            languageMode: languageMode,
            theme: theme,
            parsePolicy: syntaxParsePolicy,
            detectedIndentStrategy: detectIndentStrategy(),
            detectedLineEndings: lineEndings,
            lengthOfLongestLine: lineManager.initialLongestLine?.data.totalLength
        )
    }

    func clearSelection() {
        selection = nil
    }

    func moveCaret(to point: CGPoint) {
        if let index = characterIndex(at: point) {
            selection = NSRange(location: index, length: 0)
        }
    }

    func characterIndex(at point: CGPoint) -> Int? {
        layoutManager.closestIndex(to: point)
    }

    func updateSelection(from anchor: Int, to index: Int) {
        let start = min(anchor, index)
        let end = max(anchor, index)
        selection = NSRange(location: start, length: end - start)
        // Host selection notify is deferred via `selection` setter.
    }

    func setLanguageMode(_ languageMode: LanguageMode, completion: ((Bool) -> Void)? = nil) {
        syntaxParseGeneration += 1
        let parseGeneration = syntaxParseGeneration
        self.languageMode.cancelParse()
        let internalLanguageMode = InternalLanguageModeFactory.internalLanguageMode(
            from: languageMode,
            stringView: stringView,
            lineManager: lineManager)
        self.languageMode = internalLanguageMode
        layoutManager.languageMode = internalLanguageMode
        internalLanguageMode.parse { [weak self] finished in
            guard let self, parseGeneration == self.syntaxParseGeneration else {
                completion?(false)
                return
            }
            if finished {
                self.invalidateLines()
                self.layoutManager.setNeedsLayout()
                self.setNeedsLayout()
                self.delegate?.textInputViewDidFinishSyntaxParse(self)
            }
            completion?(finished)
        }
    }

    private func startDeferredParseIfNeeded(for state: TextViewState, generation: Int) {
        guard !state.isSyntaxTreeReady else {
            return
        }
        switch state.parsePolicy {
        case .eager:
            break
        case .deferred:
            startFullParse(generation: generation, state: state)
        case .viewport:
            startViewportParse(generation: generation, state: state, notifyOnCompletion: true)
        }
    }

    /// Full reparse of the current string (``string`` setter, ``setLanguageMode``). Invalidates the
    /// existing tree first so highlighting does not run against a stale AST while the new parse is
    /// in flight. Reads from `stringView` (via `languageMode.parse(completion:)`) rather than
    /// taking a string argument — no implementation of `parse` has ever read a passed-in string.
    private func startFullParse() {
        guard languageMode is TreeSitterInternalLanguageMode else {
            return
        }
        syntaxParseGeneration += 1
        let generation = syntaxParseGeneration
        hasNotifiedSyntaxParse = false
        inFlightViewportParseRange = nil
        languageMode.invalidateSyntaxTree()
        if syntaxParsePolicy == .viewport {
            startViewportParse(generation: generation, state: nil, notifyOnCompletion: true)
        } else {
            startFullParse(generation: generation, state: nil)
        }
    }

    private func startFullParse(generation: Int, state: TextViewState?) {
        languageMode.parse { [weak self] finished in
            guard let self, generation == self.syntaxParseGeneration else {
                return
            }
            guard finished else {
                return
            }
            self.handleSyntaxParseFinished(state: state, notify: true)
        }
    }

    private func startViewportParse(generation: Int, state: TextViewState?, notifyOnCompletion: Bool) {
        guard let treeSitterMode = languageMode as? TreeSitterInternalLanguageMode else {
            return
        }
        let window = viewportUTF16Window()
        inFlightViewportParseRange = window
        treeSitterMode.parse(coveringUTF16Range: window) { [weak self] finished in
            guard let self, generation == self.syntaxParseGeneration else {
                return
            }
            self.inFlightViewportParseRange = nil
            guard finished else {
                return
            }
            let shouldNotify = notifyOnCompletion || !self.hasNotifiedSyntaxParse
            self.handleSyntaxParseFinished(state: state, notify: shouldNotify)
        }
    }

    /// Restart a deferred or viewport parse that `textDidChange` cancelled so the keystroke
    /// would not wait on `parseLock`. Incremental apply already ran if a tree existed.
    ///
    /// A multi-site edit restarts it once, when its last edit has landed. A parse started between two sites is
    /// cancelled by the next one and only competes with it for the text.
    private func restartSyntaxParseAfterCancelledEdit() {
        guard coalescedUndo == nil else {
            syntaxParseRestartDeferred = true
            return
        }
        guard !languageMode.isSyntaxTreeReady,
              languageMode is TreeSitterInternalLanguageMode else {
            return
        }
        syntaxParseGeneration += 1
        let generation = syntaxParseGeneration
        hasNotifiedSyntaxParse = false
        inFlightViewportParseRange = nil
        if syntaxParsePolicy == .viewport {
            startViewportParse(generation: generation, state: nil, notifyOnCompletion: true)
        } else {
            startFullParse(generation: generation, state: nil)
        }
    }

    /// Reparse the visible window when ``SyntaxParsePolicy/viewport`` is active and the current
    /// tree does not cover it. Called from the viewport setter, ``TextView`` layout, and after an
    /// in-flight parse finishes (so a scroll during that parse is not dropped).
    func ensureViewportSyntaxParse() {
        guard syntaxParsePolicy == .viewport,
              let treeSitterMode = languageMode as? TreeSitterInternalLanguageMode,
              treeSitterMode.isSyntaxTreeReady else {
            return
        }
        let visible = viewportUTF16Window(overscanScreens: 0)
        // An empty range at location 0 is contained by the leading window even when the
        // viewport has moved — only skip when we still have a real visible slice inside
        // the parsed range, or when we have not scrolled yet.
        if visible.length > 0, treeSitterMode.parsedRangeContains(visible) {
            return
        }
        if visible.length == 0, viewport.minY <= 0 {
            return
        }
        let window = viewportUTF16Window()
        if inFlightViewportParseRange == window {
            return
        }
        startViewportParse(generation: syntaxParseGeneration, state: nil, notifyOnCompletion: false)
    }

    private func viewportUTF16Window(
        overscanScreens: CGFloat = TreeSitterPerformanceConstants.viewportOverscanScreens
    ) -> NSRange {
        let tuning = (languageMode as? TreeSitterInternalLanguageMode)?.tuning ?? .standard
        return ViewportParseWindow.utf16Range(
            lineManager: lineManager,
            stringLength: stringView.length,
            viewport: viewport,
            overscanScreens: overscanScreens,
            fullParseLimit: tuning.maxSyncContentLength,
            maxWindowLength: tuning.maxViewportParseUTF16Length
        )
    }

    private func handleSyntaxParseFinished(state: TextViewState?, notify: Bool) {
        state?.applyDetectedIndentStrategy()
        applySyntaxColorRefreshAfterParse()
        layoutManager.setNeedsLayout()
        setNeedsLayout()
        // A block resolved against the previous tree may have moved.
        updateFocusModeIfNeeded()
        // Every other invalidation path that can flip glyphs from stale to highlighted
        // (backing-scale change, marked-text/invisible-character toggles, …) schedules a
        // deferred flush so a layer-backed/SwiftUI host presents without depending on an
        // unrelated future layout pass. A parse landing is exactly that case for Metal's
        // hold-previous-glyphs policy (`MetalRenderer.upsertFragment`) — without this, a
        // host that never calls `layoutIfNeeded()` on its own can leave freshly-highlighted
        // colors unpresented indefinitely.
        scheduleDeferredLayoutIfNeeded()
        if notify {
            hasNotifiedSyntaxParse = true
            delegate?.textInputViewDidFinishSyntaxParse(self)
        }
        ensureViewportSyntaxParse()
    }

    func syntaxNode(at location: Int) -> SyntaxNode? {
        if let linePosition = lineManager.linePosition(at: location) {
            return languageMode.syntaxNode(at: linePosition)
        } else {
            return nil
        }
    }

    func isIndentation(at location: Int) -> Bool {
        guard let line = lineManager.line(containingCharacterAt: location) else {
            return false
        }
        let localLocation = location - line.location
        guard localLocation >= 0 else {
            return false
        }
        let indentLevel = languageMode.currentIndentLevel(of: line, using: indentStrategy)
        let indentString = indentStrategy.string(indentLevel: indentLevel)
        return localLocation <= indentString.utf16.count
    }

    func detectIndentStrategy() -> DetectedIndentStrategy {
        languageMode.detectIndentStrategy()
    }

    func textPreview(containing range: NSRange) -> TextPreview? {
        layoutManager.textPreview(containing: range)
    }

    func prepareLineForDisplay(atLocation location: Int) {
        layoutManager.prepareLineForDisplay(atLocation: location)
    }

    var laidOutCharacterRange: NSRange? {
        layoutManager.laidOutCharacterRange
    }

    func lineAnchorY(at location: Int) -> CGFloat? {
        layoutManager.lineAnchorY(at: location)
    }

    func redisplayVisibleLines() {
        layoutManager.redisplayVisibleLines()
    }

    func refreshGutterChrome() {
        gutterWidthService.invalidateLineNumberWidth()
        layoutManager.refreshGutterChrome()
        setNeedsLayout()
    }

    var gutterDecorations: [GutterDecoration] {
        get { layoutManager.gutterDecorations }
        set {
            layoutManager.gutterDecorations = newValue
            // The column's frame is set in the layout pass; without this a first decoration waited
            // for an unrelated layout (scroll, edit) before it could be clicked.
            setNeedsLayout()
        }
    }

    var gutterBookmarks: [GutterBookmark] {
        get { layoutManager.gutterBookmarks }
        set {
            layoutManager.gutterBookmarks = newValue
            // As for decorations: the column's frame is set in the layout pass.
            setNeedsLayout()
        }
    }
    var gutterBookmarkHandler: ((GutterBookmark) -> Void)? {
        get { layoutManager.gutterBookmarkHandler }
        set { layoutManager.gutterBookmarkHandler = newValue }
    }
    var gutterBookmarksDidMove: (([GutterBookmark]) -> Void)? {
        get { layoutManager.gutterBookmarksDidMove }
        set { layoutManager.gutterBookmarksDidMove = newValue }
    }
    var gutterDecorationHandler: ((Int) -> Void)? {
        get { layoutManager.gutterDecorationHandler }
        set { layoutManager.gutterDecorationHandler = newValue }
    }

    var gutterLineClickHandler: ((GutterLineClick) -> Bool)? {
        get { layoutManager.gutterLineClickHandler }
        set { layoutManager.gutterLineClickHandler = newValue }
    }

    var gutterDecorationsDidMove: (([GutterDecoration]) -> Void)? {
        get { layoutManager.gutterDecorationsDidMove }
        set { layoutManager.gutterDecorationsDidMove = newValue }
    }

    var alwaysShowGutterDecorationColumn: Bool {
        get { layoutManager.alwaysShowGutterDecorationColumn }
        set {
            guard newValue != layoutManager.alwaysShowGutterDecorationColumn else { return }
            layoutManager.alwaysShowGutterDecorationColumn = newValue
            setNeedsLayout()
        }
    }

    var reservedLineMarkerSlots: Int {
        get { layoutManager.reservedLineMarkerSlots }
        set {
            guard newValue != layoutManager.reservedLineMarkerSlots else { return }
            layoutManager.reservedLineMarkerSlots = newValue
            setNeedsLayout()
        }
    }

    var contextMenuItemsProvider: ((EditorContextMenuContext) -> [NSMenuItem])? {
        get { editMenuController.additionalItemsProvider }
        set { editMenuController.additionalItemsProvider = newValue }
    }

    func makeContextMenu(at location: Int?) -> NSMenu {
        editMenuController.contextMenu(for: self, location: location)
    }

    /// The gutter line under `point`, when a host wants gutter clicks.
    func gutterLineForClick(at point: CGPoint) -> Int? {
        guard layoutManager.gutterLineClickHandler != nil else { return nil }
        return layoutManager.gutterLine(at: point)
    }

    var lineBackgrounds: [LineBackground] {
        get { layoutManager.lineBackgrounds }
        set { layoutManager.lineBackgrounds = newValue }
    }

    /// Top of the 0-based `row` in this view's coordinates; past the end, the bottom of the last line.
    func yPosition(ofRow row: Int) -> CGFloat {
        let lineCount = lineManager.lineCount
        guard lineCount > 0 else { return textContainerInset.top }
        if row >= lineCount {
            let last = lineCount - 1
            return textContainerInset.top + lineManager.yPosition(ofRow: last) + lineManager.lineInfo(atRow: last).lineHeight
        }
        return textContainerInset.top + lineManager.yPosition(ofRow: max(row, 0))
    }

    /// The 0-based row at `y` in this view's coordinates, clamped to the document.
    func row(atYPosition y: CGFloat) -> Int {
        let lineCount = lineManager.lineCount
        guard lineCount > 0 else { return 0 }
        return lineManager.row(containingYOffset: y - textContainerInset.top) ?? (y <= textContainerInset.top ? 0 : lineCount - 1)
    }

    /// Kept on their lines through edits, and dropped when the document is replaced.
    var lineMarkers: [GutterLineMarker] {
        get { layoutManager.lineMarkers }
        set { layoutManager.lineMarkers = newValue }
    }

    var lineMarkerHandler: ((GutterLineMarker, CGRect) -> Void)? {
        get { layoutManager.lineMarkerHandler }
        set { layoutManager.lineMarkerHandler = newValue }
    }

    var gutterChangeClickHandler: ((GutterChangeClick) -> Void)? {
        get { layoutManager.gutterChangeClickHandler }
        set { layoutManager.gutterChangeClickHandler = newValue }
    }

    var hasGutterAnnotations: Bool {
        layoutManager.hasGutterAnnotations
    }

    func setGutterAnnotations(_ annotations: [GutterAnnotation?], edited: GutterAnnotation?) {
        layoutManager.setGutterAnnotations(annotations, edited: edited)
    }

    func clearGutterAnnotations() {
        layoutManager.clearGutterAnnotations()
    }

    var gutterAnnotationClickHandler: ((GutterAnnotationClick) -> Bool)? {
        get { layoutManager.gutterAnnotationClickHandler }
        set { layoutManager.gutterAnnotationClickHandler = newValue }
    }

    var gutterAnnotationHoverHandler: ((GutterAnnotationClick?) -> Void)? {
        get { layoutManager.gutterAnnotationHoverHandler }
        set { layoutManager.gutterAnnotationHoverHandler = newValue }
    }

    var highlightedGutterAnnotationID: Int? {
        get { layoutManager.highlightedGutterAnnotationID }
        set { layoutManager.highlightedGutterAnnotationID = newValue }
    }

    var showsGutterChangeStripe: Bool {
        get { layoutManager.showsGutterChangeStripe }
        set { layoutManager.showsGutterChangeStripe = newValue }
    }

    var gutterChanges: [GutterChange] {
        layoutManager.gutterChanges
    }

    func setGutterChanges(_ changes: [GutterChange]) {
        layoutManager.setGutterChanges(changes)
    }

    func clearGutterChanges() {
        layoutManager.clearGutterChanges()
    }

    func gutterAnnotation(atRow row: Int) -> GutterAnnotation? {
        layoutManager.gutterAnnotation(atRow: row)
    }

    var lineNumberColumnWidthForTesting: CGFloat {
        layoutManager.lineNumberColumnWidth
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if hasPendingFullLayout && window != nil {
            hasPendingFullLayout = false
            performFullLayout()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: EditorTraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            invalidateLines()
            layoutManager.setNeedsLayout()
        }
    }

    /// CoreText resolves a syntax-highlight token's `NSColor` to `CGColor` at typeset time
    /// (`LineTypesetter`), so a dynamic (appearance-adaptive) theme color is frozen against
    /// whatever the effective appearance was when a line was last typeset — typically off the
    /// main thread, well before any `draw(_:)` call. `traitCollectionDidChange` above is meant to
    /// catch this but never fires on macOS (`EditorTraitCollection.hasDifferentColorAppearance` is a
    /// UIKit-compat stub that always returns `false` here), so hook the real AppKit callback:
    /// force every line to re-typeset whenever the effective appearance actually changes,
    /// including when a caller forces one via `NSView.appearance` independent of the system
    /// setting.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateLines()
        layoutManager.invalidateMetalGlyphsForAppearanceChange()
        layoutManager.setNeedsLayout()
    }

    override func pressesEnded(_ presses: Set<EditorPress>, with event: EditorPressesEvent?) {
        super.pressesEnded(presses, with: event)
        if let keyCode = presses.first?.key?.keyCode, presses.count == 1 {
            if imeMarkedRange != nil {
                handleKeyPressDuringMultistageTextInput(keyCode: keyCode)
            }
        }
    }
}

// MARK: - Theming
private extension TextInputView {
    private func applyThemeToChildren() {
        updateInlayHintAppearance()
        gutterWidthService.font = theme.lineNumberFont
        applyEstimatedLineHeight()
        indentController.indentFont = theme.font
        pageGuideController.font = theme.font
        refreshIndentGuides()
        pageGuideController.guideView.hairlineWidth = theme.pageGuideHairlineWidth
        pageGuideController.guideView.hairlineColor = theme.pageGuideHairlineColor.withAlphaComponent(pageGuideHairlineOpacity)
        pageGuideController.guideView.backgroundColor = theme.pageGuideBackgroundColor
        pageGuideController.guideView.shadingColor = theme.pageGuideBackgroundColor.withAlphaComponent(0.35)
        selectionHighlightColor = theme.selectionColor
        occurrenceHighlightController.theme = theme
        // Same instance skips `theme.didSet`, so copy the guide stroke here too.
        layoutManager.syncMethodSeparatorHairline(
            color: pageGuideController.guideView.hairlineColor,
            width: pageGuideController.guideView.hairlineWidth
        )
        layoutManager.theme = theme
    }
}

// MARK: - Navigation
private extension TextInputView {
    private func handleKeyPressDuringMultistageTextInput(keyCode: EditorKeyboardHIDUsage) {
        // When editing multistage text input (that is, we have a marked text) we let the user unmark the text
        // by pressing the arrow keys or Escape. This isn't common in iOS apps but it's the default behavior
        // on macOS and I think that works quite well for plain text editors on iOS too.
        guard let imeMarkedRange = imeMarkedRange, let markedText = stringView.substring(in: imeMarkedRange) else {
            return
        }
        // We only unmark the text if the marked text contains specific characters only.
        // Some languages use multistage text input extensively and for those iOS presents a UI when
        // navigating with the arrow keys. We do not want to interfere with that interaction.
        let characterSet = CharacterSet(charactersIn: "`´^¨")
        guard markedText.rangeOfCharacter(from: characterSet.inverted) == nil else {
            return
        }
        switch keyCode {
        case .keyboardUpArrow:
            navigate(in: .up, offset: 1)
            unmarkText()
        case .keyboardRightArrow:
            navigate(in: .right, offset: 1)
            unmarkText()
        case .keyboardDownArrow:
            navigate(in: .down, offset: 1)
            unmarkText()
        case .keyboardLeftArrow:
            navigate(in: .left, offset: 1)
            unmarkText()
        case .keyboardEscape:
            unmarkText()
        }
    }

    private func navigate(in direction: EditorTextLayoutDirection, offset: Int) {
        if let selection = selection {
            if let location = lineMovementController.location(from: selection.location, in: direction, offset: offset) {
                self.selection = NSRange(location: location, length: 0)
            }
        }
    }
}

// MARK: - Layout
private extension TextInputView {
    private func layoutMetalCanvasIfNeeded() {
        // `LayoutManager.layoutLinesInViewport` presents inside its CATransaction when layout
        // ran. If this pass did not layout, still flush a pending dirty present (unhide, scale).
        metalCanvasView.presentIfDirty()
    }

    func setupMetalRenderer() {
        metalCanvasView.isHidden = false
        if layoutManager.ensureMetalRenderer() {
            metalCanvasView.setNeedsDisplay()
        } else {
            handleMetalRenderingFailure()
        }
        updateSelectionOverlayPresentationHost()
    }

    private func handleMetalRenderingFailure() {
        MetalContext.shared.markUnavailable()
        layoutManager.disableMetalRendering()
        metalCanvasView.isHidden = true
        onMetalRenderingFailure?(MetalContext.shared.failureReason ?? "Metal rendering failed")
    }

    func updateSelectionOverlayPresentationHost() {
        selectionOverlayController.setPresentationHost(
            gutterParentView,
            viewport: viewport,
            gutterWidth: totalGutterWidth
        )
        selectionOverlayController.placeAboveMetalCanvas()
    }

    private func layoutPageGuideIfNeeded() {
        if showPageGuide {
            // The width extension is used to make the page guide look "attached" to the right hand side, even when the scroll view bouncing on the right side.
            let maxContentOffsetX = contentSizeService.contentWidth - viewport.width
            let widthExtension = max(ceil(viewport.minX - maxContentOffsetX), 0)
            let xPosition = gutterWidthService.gutterWidth + textContainerInset.left + pageGuideController.columnOffset
            let width = max(bounds.width - xPosition + widthExtension, 0)
            let orrigin = CGPoint(x: xPosition, y: viewport.minY)
            let pageGuideSize = CGSize(width: width, height: viewport.height)
            pageGuideController.guideView.frame = CGRect(origin: orrigin, size: pageGuideSize)
        }
    }

    private func performFullLayout() {
        invalidateLines()
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }

    /// Lines not yet typeset take the new estimate as their height, so the document height moves.
    private func applyEstimatedLineHeight() {
        guard lineManager.estimatedLineHeight != estimatedLineHeight else {
            return
        }
        lineManager.estimatedLineHeight = estimatedLineHeight
        contentSizeService.invalidateContentSize()
    }

    private func invalidateLines() {
        for lineController in lineControllerStorage {
            lineController.lineFragmentHeightMultiplier = lineHeightMultiplier
            lineController.tabWidth = indentController.tabWidth
            lineController.kern = kern
            lineController.lineBreakMode = lineBreakMode
            lineController.invalidateSyntaxHighlighting()
        }
    }

    private func invalidateVisibleLineSyntaxHighlighting() {
        for lineController in lineControllerStorage {
            lineController.lineFragmentHeightMultiplier = lineHeightMultiplier
            lineController.tabWidth = indentController.tabWidth
            lineController.kern = kern
            lineController.lineBreakMode = lineBreakMode
        }
        layoutManager.invalidateSyntaxHighlightingOnVisibleLines()
    }

    /// Each `replaceText` bumps `contentGeneration` exactly once. Any other step means a change
    /// this set never saw, so fall back to a full minimap refresh.
    private func noteMinimapEdit(_ lineChangeSet: LineChangeSet) {
        let generation = stringView.contentGeneration
        guard let known = minimapKnownContentGeneration, generation == known &+ 1 else {
            invalidateAllMinimapRows()
            minimapKnownContentGeneration = generation
            return
        }
        minimapKnownContentGeneration = generation
        if lineChangeSet.structureRebuilt {
            invalidateAllMinimapRows()
            return
        }
        for line in lineChangeSet.editedLines {
            minimapDirtyLineIDs.insert(line.id)
        }
        for line in lineChangeSet.insertedLines {
            minimapDirtyLineIDs.insert(line.id)
        }
    }

    /// Rows are the post-parse tree's rows, so they're valid even after lines shifted.
    private func noteMinimapSyntaxRows(_ treeRows: [ClosedRange<Int>]?) {
        guard let treeRows else {
            invalidateAllMinimapRows()
            return
        }
        let lastRow = max(lineManager.lineCount - 1, 0)
        for range in treeRows {
            let lower = max(range.lowerBound, 0)
            let upper = min(range.upperBound, lastRow)
            guard lower <= upper else {
                continue
            }
            for row in lower ... upper {
                minimapDirtyLineIDs.insert(lineManager.line(atRow: row).id)
            }
        }
    }

    private func noteRowsNeedingSyntaxColor(_ lineChangeSet: LineChangeSet) {
        onStickyLinesInvalidated?()
        if lineChangeSet.structureRebuilt {
            rowsShiftedSinceSyntaxParse = true
            let rows: ClosedRange<Int>? = lineManager.lineCount > 0 ? 0 ... lineManager.lineCount - 1 : nil
            methodSeparatorController.noteLinesReplaced(
                afterRow: 0,
                removed: lineChangeSet.rebuiltFromLineCount,
                inserted: lineChangeSet.rebuiltToLineCount,
                changedRows: rows
            )
            return
        }
        if !lineChangeSet.insertedLines.isEmpty || !lineChangeSet.removedLines.isEmpty {
            // Rows recorded before this edit are now off by the delta.
            rowsShiftedSinceSyntaxParse = true
        }
        // The separator controller shifts its own rows, so the scan after the parse stays windowed.
        methodSeparatorController.noteLinesReplaced(
            afterRow: lineChangeSet.spliceRow ?? 0,
            removed: lineChangeSet.removedLines.count,
            inserted: lineChangeSet.insertedLines.count,
            changedRows: lineChangeSet.affectedRowRange(lineCount: lineManager.lineCount)
        )
        for line in lineChangeSet.editedLines {
            rowsEditedSinceSyntaxParse.insert(line.row)
        }
        for line in lineChangeSet.insertedLines {
            rowsEditedSinceSyntaxParse.insert(line.row)
        }
    }

    /// The fold scan after an edit covers the edited rows and may run before the parse lands. A
    /// parse can also change structure on rows nobody edited (closing a `/*` turns the code below
    /// it into a comment), so rescan what the root tree says changed, plus the edited rows, against
    /// the new tree. `rootRows` are in current coordinates; `nil` means the change is unknown (a
    /// keystroke discarded the previous tree), which takes a full rescan after the edit debounce.
    private func rescanFoldsAfterParse(rootRows: [ClosedRange<Int>]?, editedRows: Set<Int>) {
        guard foldingModel.isEnabled, languageMode is TreeSitterInternalLanguageMode else {
            return
        }
        let lastRow = lineManager.lineCount - 1
        guard let rootRows else {
            codeFoldingManager.invalidateTreeSitterProviderForEdit(
                changedRows: nil,
                lineCount: lineManager.lineCount,
                previousLineCount: lineManager.lineCount,
                spliceRow: 0
            )
            codeFoldingManager.scheduleUpdate(full: true, afterEdit: true)
            return
        }
        let lower = (rootRows.map(\.lowerBound) + editedRows).min()
        let upper = (rootRows.map(\.upperBound) + editedRows).max()
        guard let lower, let upper, lastRow >= 0 else {
            return
        }
        let rows = min(max(lower, 0), lastRow) ... min(max(upper, lower, 0), lastRow)
        codeFoldingManager.invalidateTreeSitterProviderForEdit(
            changedRows: rows,
            lineCount: lineManager.lineCount,
            previousLineCount: lineManager.lineCount,
            spliceRow: rows.lowerBound
        )
        codeFoldingManager.scheduleUpdate(dirtyRows: rows, afterEdit: true)
    }

    private func applySyntaxColorRefreshAfterParse() {
        onStickyLinesInvalidated?()
        var rows = rowsEditedSinceSyntaxParse
        let rowsShifted = rowsShiftedSinceSyntaxParse
        rowsEditedSinceSyntaxParse.removeAll()
        rowsShiftedSinceSyntaxParse = false
        let treeRows = (languageMode as? TreeSitterInternalLanguageMode)?.consumePendingSyntaxRows()
        noteMinimapSyntaxRows(treeRows)
        rescanFoldsAfterParse(
            rootRows: (languageMode as? TreeSitterInternalLanguageMode)?.consumePendingRootSyntaxRows(),
            editedRows: rowsShifted ? [] : rows
        )
        let lastRow = max(lineManager.lineCount - 1, 0)
        guard let treeRows, !rowsShifted else {
            invalidateVisibleLineSyntaxHighlighting()
            if !rowsShifted {
                layoutManager.invalidateSyntaxColors(onRows: rows, lineManager: lineManager)
            }
            if let treeRows {
                // Lines moved: rows recorded here are stale, but the separator controller shifted
                // its own. The tree's changed ranges are in current coordinates.
                let lower = treeRows.map(\.lowerBound).min().map { min(max($0, 0), lastRow) }
                let upper = treeRows.map(\.upperBound).max().map { min(max($0, 0), lastRow) }
                methodSeparatorController.recomputeAfterParse(changedRows: lower.flatMap { lower in
                    upper.map { lower ... max(lower, $0) }
                })
            } else {
                methodSeparatorController.recompute()
            }
            return
        }
        for range in treeRows {
            let lower = max(range.lowerBound, 0)
            let upper = min(range.upperBound, lastRow)
            guard lower <= upper else {
                continue
            }
            for row in lower ... upper {
                rows.insert(row)
            }
        }
        // A line still showing color-shifted guesses must get real colors from this tree.
        rows.formUnion(layoutManager.visibleStaleColorRows())
        layoutManager.invalidateSyntaxColors(onRows: rows, lineManager: lineManager)
        methodSeparatorController.recomputeAfterParse(changedRows: rows.min().flatMap { lower in
            rows.max().map { lower ... $0 }
        })
    }

    private func setupContentSizeObserver() {
        contentSizeService.$isContentSizeInvalid.filter { $0 }.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.textInputViewDidInvalidateContentSize(self)
            }
        }.store(in: &cancellables)
    }

    private func setupGutterWidthObserver() {
        gutterWidthService.didUpdateGutterWidth.sink { [weak self] in
            guard let self else { return }
            // Gutter width is often published while layoutGutter() reads lineNumberWidth.
            // Defer invalidation so we do not setNeedsLayout / invalidateLines mid-pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.setNeedsLayout()
                self.invalidateLines()
                self.layoutManager.setNeedsLayout()
                self.delegate?.textInputViewDidChangeGutterWidth(self)
            }
        }.store(in: &cancellables)
    }

    private func setupFoldingObserver() {
        foldingModel.didChangeFolds.sink { [weak self] in
            self?.adjustSelectionForFoldingIfNeeded()
            self?.foldPreviewController.dismiss()
            self?.scopeHighlightController.regionsDidChange()
            // A scan lands on its own: lines hid or came back and moved, and nothing else asks for
            // a layout pass (a click did, which is why the text only appeared then).
            self?.layoutManager.setNeedsLayout()
            self?.setNeedsLayout()
            self?.onFoldsChanged?()
        }.store(in: &cancellables)
    }

    private func sanitizedSelection(_ range: NSRange?) -> NSRange? {
        guard let range else {
            return nil
        }
        let folded = foldingModel.isEnabled ? foldingModel.adjustedSelection(range) : range
        return snappingToGraphemeBoundaries(folded)
    }

    /// Two composed-character lookups. A caret or an edit that is already on a boundary
    /// comes back unchanged, so arrow keys and ordinary typing do not pay a document walk.
    private func snappingToGraphemeBoundaries(_ range: NSRange) -> NSRange {
        GraphemeBoundary.snap(range, utf16Length: stringView.length) {
            stringView.rangeOfComposedCharacterSequence(at: $0)
        }
    }

    /// Edits keep the units they name and only step off a split surrogate pair
    /// (``GraphemeBoundary/snapToScalars(_:utf16Length:unitsAround:)``).
    private func snappingToScalarBoundaries(_ range: NSRange) -> NSRange {
        GraphemeBoundary.snapToScalars(range, utf16Length: stringView.length) {
            stringView.substring(in: $0)
        }
    }

    private func adjustSelectionForFoldingIfNeeded() {
        if multiSelectionController.hasMultipleSelections {
            let adjustedSelections = multiSelectionController.selections.map { foldingModel.adjustedSelection($0) }
            if adjustedSelections != multiSelectionController.selections {
                applyMappedSelections(adjustedSelections, notifyDelegate: false)
            }
            return
        }
        guard let currentSelection = _selectedRange else {
            return
        }
        let adjustedSelection = foldingModel.adjustedSelection(currentSelection)
        guard adjustedSelection != currentSelection else {
            return
        }
        selection = adjustedSelection
    }
}

extension TextInputView {
    /// The sticky-line scopes around `row`, outermost first (see ``StickyScopeResolver``). Empty
    /// without a syntax tree or a language configuration.
    func stickyScopes(containingRow row: Int) -> [StickyScope] {
        guard row > 0, row < lineManager.lineCount,
              let mode = languageMode as? TreeSitterInternalLanguageMode,
              let configuration = languageConfiguration,
              let root = mode.rootSyntaxNode else {
            return []
        }
        return StickyScopeResolver.scopes(containingRow: row, root: root, configuration: configuration)
    }

    /// Whether sticky lines have a syntax tree to work from.
    var hasStickyScopeSource: Bool {
        languageMode is TreeSitterInternalLanguageMode && languageConfiguration != nil
    }

    /// X, in content coordinates, where a line's text starts.
    var stickyTextOriginX: CGFloat {
        layoutManager.leadingLineSpacing
    }

    /// Width of the gutter, which sticky lines repeat, or 0 when the gutter takes no room.
    var stickyGutterWidth: CGFloat {
        max(layoutManager.leadingLineSpacing - textContainerInset.left, 0)
    }

    /// Where the gutter right-aligns its line numbers, in the gutter's own coordinates, or nil
    /// without line numbers. Sticky lines draw their number against the same edge.
    var stickyLineNumberColumn: (x: CGFloat, width: CGFloat)? {
        guard showLineNumbers else { return nil }
        return (layoutManager.lineNumberColumnX, layoutManager.lineNumberColumnWidth)
    }

    /// Width of the gutter the Metal canvas and the selection chrome must stay clear of.
    var totalGutterWidth: CGFloat {
        layoutManager.totalGutterWidth
    }

    /// Height of a one-row sticky line: a single unwrapped line of the editor's font.
    var stickyRowHeight: CGFloat {
        (theme.font.totalLineHeight * lineHeightMultiplier).rounded(.up)
    }

    /// The text of `row` (without its line break), highlighted like the editor. A handle-free,
    /// synchronous read for the few rows a sticky panel shows.
    func stickyLineContent(forRow row: Int) -> NSAttributedString? {
        guard row >= 0, row < lineManager.lineCount else {
            return nil
        }
        let info = lineManager.lineInfo(atRow: row)
        let range = NSRange(location: info.location, length: info.length)
        guard let string = stringView.substring(in: range) else {
            return nil
        }
        let attributed = NSMutableAttributedString(string: string)
        let defaultAttributes = DefaultStringAttributes(textColor: theme.textColor, font: theme.font, kern: kern,
                                                        tabWidth: indentController.tabWidth)
        defaultAttributes.apply(to: attributed)
        let highlighter = languageMode.createLineSyntaxHighlighter()
        (highlighter as? TreeSitterSyntaxHighlighter)?.semanticHighlights = semanticHighlights
        highlighter.theme = theme
        if highlighter.canHighlight, !string.isEmpty {
            let byteRange = ByteRange(location: ByteCount(utf16Length: info.location),
                                      length: ByteCount(utf16Length: info.length))
            highlighter.syntaxHighlight(LineSyntaxHighlighterInput(attributedString: attributed,
                                                                   byteRange: byteRange,
                                                                   hasOnlyDefaultAttributes: true))
        }
        normalizeFontSizes(of: attributed)
        return attributed
    }

    /// Gives every run the editor font's size, keeping its traits (bold, italic). A pinned row has
    /// the height of one editor line, so a theme's scaled Markdown headings (`markup.heading.1`
    /// at 1.6x) would spill out of it.
    private func normalizeFontSizes(of attributed: NSMutableAttributedString) {
        let size = theme.font.pointSize
        let full = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.font, in: full) { value, range, _ in
            guard let font = value as? NSFont, font.pointSize != size else {
                return
            }
            attributed.addAttribute(.font, value: NSFont(descriptor: font.fontDescriptor, size: size) ?? font, range: range)
        }
    }

    /// Highlighted lines for the scrollbar preview. Reads each row through ``lineInfo(atRow:)`` and
    /// a capped substring — no line handle, and never the whole buffer. A line past
    /// ``EditorFragmentPreview/maximumLineLength`` is cut.
    func editorFragmentPreviewContent(forRows rows: [Int]) -> EditorFragmentPreviewContent? {
        guard !rows.isEmpty else {
            return nil
        }
        let defaultAttributes = DefaultStringAttributes(
            textColor: theme.textColor,
            font: theme.font,
            kern: kern,
            tabWidth: indentController.tabWidth
        )
        let highlighter = languageMode.createLineSyntaxHighlighter()
        (highlighter as? TreeSitterSyntaxHighlighter)?.semanticHighlights = semanticHighlights
        highlighter.theme = theme
        let lines: [EditorFragmentPreviewLine] = rows.compactMap { row in
            guard row >= 0, row < lineManager.lineCount else {
                return nil
            }
            let info = lineManager.lineInfo(atRow: row)
            let capped = min(info.length, EditorFragmentPreview.maximumLineLength)
            let range = NSRange(location: info.location, length: capped)
            guard let string = stringView.substring(in: range) else {
                return nil
            }
            let attributed = NSMutableAttributedString(string: string)
            defaultAttributes.apply(to: attributed)
            if highlighter.canHighlight, !string.isEmpty {
                let byteRange = ByteRange(
                    location: ByteCount(utf16Length: info.location),
                    length: ByteCount(utf16Length: capped)
                )
                highlighter.syntaxHighlight(LineSyntaxHighlighterInput(
                    attributedString: attributed,
                    byteRange: byteRange,
                    hasOnlyDefaultAttributes: true
                ))
            }
            normalizeFontSizes(of: attributed)
            if capped < info.length {
                attributed.append(NSAttributedString(string: "…", attributes: [
                    .font: theme.font,
                    .foregroundColor: theme.textColor
                ]))
            }
            return EditorFragmentPreviewLine(number: row + 1, text: attributed)
        }
        guard !lines.isEmpty else {
            return nil
        }
        return EditorFragmentPreviewContent(
            lines: lines,
            rowHeight: stickyRowHeight,
            textBackgroundColor: backgroundColor ?? .textBackgroundColor,
            lineNumberColor: theme.lineNumberColor,
            lineNumberFont: theme.lineNumberFont,
            borderColor: theme.gutterHairlineColor
        )
    }

    func updateFoldPreview(at point: CGPoint) {
        let hit = layoutManager.foldPlaceholderHitTest(at: point)
        foldPreviewController.mouseMoved(
            at: point,
            placeholderRect: hit?.0,
            region: hit?.1
        )
    }

    func dismissFoldPreview() {
        foldPreviewController.dismiss()
    }

    /// The header line, the lines `region` hides and its closing bracket line, highlighted like the
    /// editor, for the hover preview (at most `maximumLines` rows; a hover-only path).
    func foldPreviewContent(for region: FoldRegion, maximumLines: Int) -> FoldPreviewContent? {
        let headerRow = region.lineRange.lowerBound
        guard headerRow < lineManager.lineCount else {
            return nil
        }
        var rows = Array(headerRow ... min(region.lineRange.upperBound, lineManager.lineCount - 1))
        // The fold ends before its closing bracket line, which stays visible under the chip.
        let closingRow = region.lineRange.upperBound + 1
        if closingRow < lineManager.lineCount, isClosingBracketLine(atRow: closingRow) {
            rows.append(closingRow)
        }
        let hiddenLineCount = max(rows.count - maximumLines, 0)
        if hiddenLineCount > 0 {
            rows = Array(rows.prefix(maximumLines))
        }
        let highlighter = languageMode.createLineSyntaxHighlighter()
        (highlighter as? TreeSitterSyntaxHighlighter)?.semanticHighlights = semanticHighlights
        highlighter.theme = theme
        let defaultAttributes = DefaultStringAttributes(textColor: theme.textColor, font: theme.font, kern: kern,
                                                        tabWidth: indentController.tabWidth)
        let lines: [FoldPreviewLine] = rows.compactMap { row in
            let line = lineManager.line(atRow: row)
            let range = NSRange(location: line.location, length: line.data.totalLength)
            guard let string = stringView.substring(in: range) else {
                return nil
            }
            let attributed = NSMutableAttributedString(string: string)
            defaultAttributes.apply(to: attributed)
            if highlighter.canHighlight {
                highlighter.syntaxHighlight(LineSyntaxHighlighterInput(attributedString: attributed,
                                                                       byteRange: line.data.totalByteRange,
                                                                       hasOnlyDefaultAttributes: true))
            }
            let delimiterLength = string.reversed().prefix { $0.isNewline }.map { String($0).utf16.count }.reduce(0, +)
            attributed.deleteCharacters(in: NSRange(location: attributed.length - delimiterLength, length: delimiterLength))
            return FoldPreviewLine(number: row + 1, text: attributed)
        }
        guard !lines.isEmpty else {
            return nil
        }
        let visible = visibleRect
        let header = lineManager.lineInfo(atRow: headerRow)
        return FoldPreviewContent(
            lines: lines,
            hiddenLineCount: hiddenLineCount,
            rowHeight: theme.font.lineHeight * lineHeightMultiplier,
            textBackgroundColor: backgroundColor ?? .textBackgroundColor,
            textColor: theme.textColor,
            lineNumberColor: theme.lineNumberColor,
            lineNumberFont: theme.lineNumberFont,
            borderColor: theme.gutterHairlineColor,
            anchorRect: CGRect(x: visible.minX,
                               y: textContainerInset.top + lineManager.yPosition(ofRow: headerRow),
                               width: visible.width,
                               height: header.lineHeight)
        )
    }

    private func isClosingBracketLine(atRow row: Int) -> Bool {
        let range = lineManager.contentRange(atRow: row)
        guard range.length > 0, let text = stringView.substring(in: range) else {
            return false
        }
        guard let first = text.first(where: { !$0.isWhitespace }) else {
            return false
        }
        return "})]".contains(first)
    }

    func performCollapseRegion() {
        performFoldingAction { foldingModel.collapseRegion(atCaret: $0) }
    }

    func performExpandRegion() {
        performFoldingAction { foldingModel.expandRegion(atCaret: $0) }
    }

    func performCollapseAllRegions() {
        guard foldingModel.isEnabled else { return }
        foldingModel.collapseAllRegions()
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }

    func performExpandAllRegions() {
        guard foldingModel.isEnabled else { return }
        foldingModel.expandAllRegions()
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }

    func performCollapseRegionRecursively() {
        performFoldingAction { foldingModel.collapseRegionRecursively(atCaret: $0) }
    }

    func performExpandRegionRecursively() {
        performFoldingAction { foldingModel.expandRegionRecursively(atCaret: $0) }
    }

    private func performFoldingAction(_ action: (Int) -> Void) {
        guard foldingModel.isEnabled else {
            return
        }
        let caret = _selectedRange?.location ?? 0
        action(caret)
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }

    /// Repaints syntax colours on lines touched by `utf16Ranges`, e.g. after semantic highlights changed.
    func refreshSyntaxColors(forUTF16Ranges utf16Ranges: [NSRange]) {
        var lineIDs = Set<DocumentLineNodeID>()
        for range in utf16Ranges where range.length > 0 || range.location < stringView.length {
            let clamped = NSIntersectionRange(range, NSRange(location: 0, length: stringView.length))
            guard clamped.length > 0 else { continue }
            if let startLine = lineManager.line(containingCharacterAt: clamped.location) {
                lineIDs.insert(startLine.id)
            }
            let endLocation = max(clamped.upperBound - 1, clamped.location)
            if let endLine = lineManager.line(containingCharacterAt: endLocation) {
                lineIDs.insert(endLine.id)
            }
        }
        guard !lineIDs.isEmpty else { return }
        for lineID in lineIDs {
            lineControllerStorage[lineID]?.invalidateSyntaxHighlighting()
        }
        for lineID in lineIDs where layoutManager.currentlyVisibleLineIDs.contains(lineID) {
            layoutManager.redisplayLines(withIDs: [lineID])
        }
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }

    /// Repaints every line's syntax colours, e.g. after a theme change.
    func refreshSyntaxColors() {
        for lineController in lineControllerStorage {
            lineController.invalidateSyntaxHighlighting()
        }
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }
}

// MARK: - Multi Selection
extension TextInputView {
    /// Sets the selections. `reversed` and `primaryIndex` refer to `ranges` in the order given; sorting and
    /// merging keep track of them.
    func applySelectedRanges(_ ranges: [NSRange], reversed: [Bool]? = nil, primaryIndex: Int = 0, notifyDelegate: Bool = true) {
        let sanitized = ranges.map { sanitizedSelection($0) ?? $0 }
        applySelections(SelectionSet(sanitized, reversed: reversed, primaryIndex: primaryIndex), notifyDelegate: notifyDelegate)
    }

    /// Sets the selections a command computed one for one from the current ones, so each keeps its direction
    /// and the primary stays the primary. Call it while the pre-command selections are still current.
    func applyMappedSelections(_ ranges: [NSRange], notifyDelegate: Bool = true) {
        let current = multiSelectionController.current
        applySelectedRanges(ranges,
                            reversed: ranges.count == current.ranges.count ? current.reversed : nil,
                            primaryIndex: current.primaryIndex,
                            notifyDelegate: notifyDelegate)
    }

    /// Records `range` as the only selection. It is reversed when `selectionAnchor` is its end.
    private func setSingleSelection(_ range: NSRange?) {
        guard let range else {
            multiSelectionController.set(.empty)
            return
        }
        multiSelectionController.setSelections([range], reversed: [range.length > 0 && selectionAnchor == range.upperBound])
    }

    /// The selections an undo step puts back. `ranges` are in any order, `primaryIndex` counts in document order.
    /// Before the edit is applied they are the current selections, whose directions are then kept too.
    func selectionsToRestore(_ ranges: [NSRange], primaryIndex: Int) -> SelectionSet {
        let current = multiSelectionController.current
        if current.ranges.count == ranges.count {
            if current.ranges == ranges { return current }
            if ranges.count > 1, current.ranges == ranges.reversed() { return current }
        }
        return SelectionSet(ranges.sorted { $0.location < $1.location }, primaryIndex: primaryIndex)
    }

    /// Puts back selections an undo step recorded. The text is back, but a recorded offset may still be inside a
    /// character (a caller can name any) or a fold collapsed since, so each is snapped again.
    func restoreSelections(_ selections: SelectionSet) {
        applySelectedRanges(selections.ranges, reversed: selections.reversed, primaryIndex: selections.primaryIndex, notifyDelegate: false)
    }

    private func applySelections(_ selections: SelectionSet, notifyDelegate: Bool) {
        let normalized = selections.ranges
        isApplyingMultipleSelectionUpdate = true
        multiSelectionController.set(selections)
        if let primary = selections.primary {
            selectionAnchor = selections.reversed[selections.primaryIndex] ? primary.upperBound : primary.location
        }
        let primary = multiSelectionController.primarySelection
        if primary != _selectedRange {
            // A nil primary (normalized to an empty set) legitimately clears the selection —
            // e.g. a block selection collapsing to nothing off the end of the document.
            _selectedRange = primary
        } else {
            layoutManager.selectedRange = _selectedRange
            layoutManager.setNeedsLayoutLineSelection()
            selectionOverlayController.selectionDidChange()
            setNeedsLayout()
        }
        isApplyingMultipleSelectionUpdate = false
        if !isApplyingSnippetSelection {
            invalidateSnippetSessionIfSelectionLeftStops(normalized)
        }
        updateFocusModeIfNeeded()
        if notifyDelegate {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.textInputViewDidChangeSelection(self)
            }
        }
    }

    /// Recomputes Focus Mode's focused ranges for the current selection set and redraws only if
    /// they actually changed — a caret move that stays within the same sentence/paragraph costs
    /// nothing beyond the resolver call.
    /// The fenced or indented code block of a block-structured language (Markdown) containing
    /// `location`, from whole first line to end of last line. Reads the root tree on purpose: an
    /// injected language inside the block (json in a ```json fence) has no such ancestor.
    private func focusBlockRange(at location: Int) -> NSRange? {
        guard focusModeController.isEnabled,
              let mode = languageMode as? TreeSitterInternalLanguageMode,
              let root = mode.rootSyntaxNode,
              let row = lineManager.row(containingCharacterAt: location) else {
            return nil
        }
        var node: TreeSitterNode? = root.descendantForRange(from: TreeSitterTextPoint(row: UInt32(row), column: 0),
                                                            to: TreeSitterTextPoint(row: UInt32(row), column: 0))
        while let current = node {
            if current.type == "fenced_code_block" || current.type == "indented_code_block" {
                let startRow = Int(current.startPoint.row)
                var endRow = Int(current.endPoint.row)
                // The block's end point sits at column 0 of the line after its last one.
                if current.endPoint.column == 0, endRow > startRow {
                    endRow -= 1
                }
                guard startRow <= row, row <= endRow, endRow < lineManager.lineCount else {
                    return nil
                }
                let start = lineManager.contentRange(atRow: startRow).location
                let end = lineManager.contentRange(atRow: endRow).upperBound
                return NSRange(location: start, length: end - start)
            }
            node = current.parent
        }
        return nil
    }

    private func updateFocusModeIfNeeded() {
        guard focusModeController.updateFocusedRanges(for: selectedRanges) else {
            return
        }
        layoutManager.setNeedsLayout()
        setNeedsLayout()
    }

    func collapseMultiSelectionToPrimary() {
        guard multiSelectionController.hasMultipleSelections else {
            return
        }
        let current = multiSelectionController.current
        if let primary = current.primary {
            applySelectedRanges([primary], reversed: [current.reversed[current.primaryIndex]])
        }
    }

    /// Snapshots the current selection state into caret-set history before an additive multi-caret
    /// mutation, so ⌘U / `undoLastCaretChange()` can step back to it. Seeds the multi-selection
    /// controller with the current primary selection first when it isn't tracking anything yet, so
    /// the snapshot reflects the real pre-mutation state (one range) rather than an empty array.
    private func pushCaretHistory() {
        if multiSelectionController.selections.isEmpty, let primary = selection {
            setSingleSelection(primary)
        }
        multiSelectionController.pushHistory()
    }

    func addSelection(at location: Int) {
        let range = sanitizedSelection(NSRange(location: location, length: 0)) ?? NSRange(location: location, length: 0)
        pushCaretHistory()
        let current = multiSelectionController.current
        applySelectedRanges(current.ranges + [range], reversed: current.reversed + [false], primaryIndex: current.primaryIndex)
    }

    /// ⌥-click: adds a caret, or removes the selection that is already there unless it is the only one.
    func toggleCaret(at location: Int) {
        let current = multiSelectionController.current
        guard current.ranges.count > 1,
              let index = current.ranges.firstIndex(where: { location >= $0.location && location <= $0.upperBound }) else {
            addSelection(at: location)
            return
        }
        pushCaretHistory()
        removeSelection(at: index)
    }

    /// Drops one of several selections. When it was the primary, the one before it (or the first) takes over.
    private func removeSelection(at index: Int) {
        let current = multiSelectionController.current
        var (ranges, reversed) = (current.ranges, current.reversed)
        ranges.remove(at: index)
        reversed.remove(at: index)
        let primary = index <= current.primaryIndex ? current.primaryIndex - 1 : current.primaryIndex
        applySelectedRanges(ranges, reversed: reversed, primaryIndex: max(primary, 0))
    }

    func addSelectionsOnEachLine() {
        guard let currentSelection = selection, currentSelection.length > 0 else {
            return
        }
        guard let (startLine, endLine) = lineManager.startAndEndLine(in: currentSelection) else {
            return
        }
        var ranges: [NSRange] = []
        for row in startLine.index...endLine.index {
            let line = lineManager.line(atRow: row)
            ranges.append(NSRange(location: line.location, length: 0))
        }
        pushCaretHistory()
        applySelectedRanges(ranges)
    }

    /// Puts a caret at the end of every line the selection touches (IntelliJ "Add Carets to Line
    /// Ends", Zed "Split Selection Into Lines"). The last line's caret sits where the selection ends
    /// when that is before the line's end. A line the selection only reaches at its very start is
    /// not touched (`startAndEndLine` looks at the last selected character).
    func addCaretsToLineEnds() {
        guard let currentSelection = selection, currentSelection.length > 0,
              let (startLine, endLine) = lineManager.startAndEndLine(in: currentSelection) else {
            return
        }
        var ranges: [NSRange] = []
        for row in startLine.index...endLine.index {
            let line = lineManager.line(atRow: row)
            let lineEnd = line.location + line.data.length
            ranges.append(NSRange(location: min(lineEnd, currentSelection.upperBound), length: 0))
        }
        pushCaretHistory()
        applySelectedRanges(ranges)
    }

    /// One selection per line the selection spans, each covering what was selected on that line (Zed "Split
    /// Selection Into Lines"); an empty interior line becomes a caret. No-op unless the selection spans lines.
    func splitSelectionIntoLines() {
        guard let current = selection, current.length > 0,
              let (startLine, endLine) = lineManager.startAndEndLine(in: current),
              endLine.index > startLine.index else {
            return
        }
        var ranges: [NSRange] = []
        for row in startLine.index...endLine.index {
            let line = lineManager.line(atRow: row)
            let lower = max(current.location, line.location)
            let upper = min(current.upperBound, line.location + line.data.length)
            ranges.append(NSRange(location: lower, length: max(upper - lower, 0)))
        }
        pushCaretHistory()
        applySelectedRanges(ranges)
    }

    /// What the occurrence commands search: a piece-tree buffer is read through a ranged snapshot
    /// (copying it into one string made ⌘D, ⌘K ⌘D and ⌘⇧L O(document) on the main thread, F20);
    /// a contiguous buffer is bounded by the piece-tree threshold, so its string is used as is.
    private func occurrenceSource() -> any FindTextSource {
        stringView.contentSnapshot() ?? StringFindTextSource(stringView.string as String)
    }

    func selectNextOccurrence() {
        addOccurrence(forward: true)
    }

    /// The mirror of ``selectNextOccurrence()``: adds the closest match before the primary selection.
    func selectPreviousOccurrence() {
        addOccurrence(forward: false)
    }

    /// With a caret, selects its word. Otherwise adds the closest match after (or before) the primary selection
    /// that is not selected yet, continuing from the other end of the document, and makes it the primary, so
    /// the view follows it and the next press goes on from there. No-op when every match is selected.
    private func addOccurrence(forward: Bool) {
        if selection?.length == 0,
           let wordRange = SelectNextOccurrence.wordRange(at: selection?.location ?? 0, documentLength: stringView.length, tokenizer: tokenizer) {
            pushCaretHistory()
            applySelectedRanges([wordRange])
            return
        }
        guard let primary = selection, primary.length > 0,
              let added = unselectedOccurrence(of: primary, forward: forward) else {
            return
        }
        // Selections that are not occurrences (another length) are dropped, as they always were.
        let ranges = selectedRanges.filter { $0.length == primary.length }
        pushCaretHistory()
        applySelectedRanges(ranges + [added], primaryIndex: ranges.count)
    }

    /// The closest match of the text in `origin`, after or before it and then around the end of the document,
    /// that overlaps no selection.
    private func unselectedOccurrence(of origin: NSRange, forward: Bool) -> NSRange? {
        guard let query = text(in: origin), !query.isEmpty else {
            return nil
        }
        let source = occurrenceSource()
        let taken = selectedRanges
        func overlapsSelection(_ range: NSRange) -> Bool {
            var (low, high) = (0, taken.count)
            while low < high {
                let middle = (low + high) / 2
                if taken[middle].upperBound <= range.location { low = middle + 1 } else { high = middle }
            }
            return low < taken.count && taken[low].location < range.upperBound
        }
        var location = forward ? origin.upperBound : origin.location
        var wrapped = false
        while true {
            let match = forward
                ? SelectNextOccurrence.nextMatch(for: query, length: origin.length, in: source, after: location)
                : SelectNextOccurrence.previousMatch(for: query, length: origin.length, in: source, before: location)
            if let match, !wrapped || (forward ? match.location < origin.location : match.location > origin.location) {
                if !overlapsSelection(match) { return match }
                location = forward ? match.upperBound : match.location
            } else if wrapped {
                return nil
            } else {
                wrapped = true
                location = forward ? 0 : stringView.length
            }
        }
    }

    /// Replaces the occurrence added last (the primary) with the next match, so a match can be left out without
    /// losing the others. No-op with fewer than two selections.
    func skipCurrentOccurrence() {
        let current = multiSelectionController.current
        guard current.ranges.count > 1, let primary = current.primary, primary.length > 0,
              let next = unselectedOccurrence(of: primary, forward: true) else {
            return
        }
        var ranges = current.ranges
        ranges[current.primaryIndex] = next
        pushCaretHistory()
        applySelectedRanges(ranges, primaryIndex: current.primaryIndex)
    }

    /// Removes the occurrence added last (the primary). No-op with fewer than two selections.
    func unselectLastOccurrence() {
        guard multiSelectionController.hasMultipleSelections else {
            return
        }
        pushCaretHistory()
        removeSelection(at: multiSelectionController.primaryIndex)
    }

    /// Moves every caret to the bracket matching the one it touches, or to just after the
    /// innermost enclosing opening bracket. A selection collapses to a caret at its end. Carets
    /// with no bracket nearby stay where they are.
    func goToMatchingBracket() {
        var moved = false
        let length = stringView.length
        let targets = selectedRanges.map { range -> NSRange in
            let origin = range.length == 0 ? range.location : range.upperBound
            guard let target = BracketNavigation.target(from: origin, documentLength: length,
                                                        isStructural: { self.isStructuralBracket(at: $0) },
                                                        substring: { stringView.substring(in: $0) }),
                  target != origin || range.length > 0 else {
                return range
            }
            moved = true
            return NSRange(location: target, length: 0)
        }
        guard moved else {
            return
        }
        let primary = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        pushCaretHistory()
        applySelectedRanges(targets, primaryIndex: primary)
    }

    /// Selects every occurrence of the current query in the document. If the selection is empty,
    /// the word under the caret becomes the query first (matching `selectNextOccurrence()`).
    func selectAllOccurrences() {
        let queryRange: NSRange?
        if let selection, selection.length > 0 {
            queryRange = selection
        } else {
            queryRange = SelectNextOccurrence.wordRange(at: selection?.location ?? 0, documentLength: stringView.length, tokenizer: tokenizer)
        }
        guard let queryRange, let query = text(in: queryRange), !query.isEmpty else {
            return
        }
        let matches = SelectNextOccurrence.allMatches(for: query, in: occurrenceSource())
        guard !matches.isEmpty else {
            return
        }
        pushCaretHistory()
        applySelectedRanges(matches, primaryIndex: matches.firstIndex { $0.location >= queryRange.location } ?? 0)
    }

    /// Adds a new caret one visual line above the topmost caret (`.up`) or below the bottommost
    /// caret (`.down`), reusing the same fragment-local vertical movement plain arrow keys use.
    /// No-op at a document edge, where movement can't advance past the existing caret.
    private func addCaret(in direction: EditorTextLayoutDirection) {
        let carets = selectedRanges.filter { $0.length == 0 }
        guard let source = direction == .up
            ? carets.min(by: { $0.location < $1.location })
            : carets.max(by: { $0.location < $1.location }) else {
            return
        }
        // Adding carets through a short line keeps the x the run started from, like moving one does.
        beginVerticalMoves(from: [source.location])
        defer { endVerticalMoves() }
        guard let newLocation = lineMovementController.location(from: source.location, in: direction, offset: 1),
              newLocation != source.location else {
            return
        }
        // addSelection(at:) pushes its own caret-history snapshot before mutating.
        addSelection(at: newLocation)
    }

    func addCaretAbove() {
        addCaret(in: .up)
    }

    func addCaretBelow() {
        addCaret(in: .down)
    }

    func undoLastCaretChange() {
        guard multiSelectionController.undoLastCaretChange() else {
            return
        }
        applySelections(multiSelectionController.current, notifyDelegate: true)
    }

    /// Replaces, at every selection, the range beginning `relativeStartOffset` UTF-16 units from
    /// that selection's own start and extending `length` units — the same relative edit applied
    /// identically at every caret. Used by EditorIntelligence completion acceptance to apply a
    /// completion at every multi-cursor site once its replacement range relative to the primary
    /// caret is known. No-op when only one selection is active.
    func replaceAtAllSelections(relativeStartOffset: Int, length: Int, with text: String) {
        guard multiSelectionController.hasMultipleSelections else {
            return
        }
        let documentLength = stringView.length
        let editRanges = multiSelectionController.selections.map { selection -> NSRange in
            let location = min(max(selection.location + relativeStartOffset, 0), documentLength)
            let clampedLength = min(max(length, 0), documentLength - location)
            return NSRange(location: location, length: clampedLength)
        }
        insertTextAtAllSelections(text, at: editRanges)
    }

    func moveAllSelections(in direction: EditorTextLayoutDirection) {
        endBlockSelectionUnlessSticky()
        var newSelections: [NSRange] = []
        for range in selectedRanges {
            if range.length > 0 {
                // Like a single selection (and NSTextView): collapse to the near edge, don't move on.
                let edge = direction == .left || direction == .up ? range.location : range.upperBound
                newSelections.append(NSRange(location: edge, length: 0))
                continue
            }
            guard let newLocation = lineMovementController.location(from: range.location, in: direction, offset: 1) else {
                newSelections.append(range)
                continue
            }
            newSelections.append(NSRange(location: newLocation, length: 0))
        }
        applyMappedSelections(newSelections)
    }
}

// MARK: - Block Selection
extension TextInputView {
    func beginBlockSelection(at point: CGPoint) {
        let row = layoutManager.lineIndex(forYPosition: point.y)
        blockSelectionController.begin(at: BlockSelectionAnchor(lineIndex: row, xPosition: point.x))
        applyMaterializedBlockSelection()
    }

    func extendBlockSelection(to point: CGPoint) {
        guard blockSelectionController.isActive else {
            beginBlockSelection(at: point)
            return
        }
        let row = layoutManager.lineIndex(forYPosition: point.y)
        blockSelectionController.extend(to: BlockSelectionAnchor(lineIndex: row, xPosition: point.x))
        applyMaterializedBlockSelection()
    }

    func endBlockSelection() {
        blockSelectionController.end()
    }

    /// Starts a block selection anchored at the current primary caret, if one isn't already
    /// active. Shared by keyboard block-extension (⌃⇧←/→/↑/↓) and Option+Shift-drag, both of
    /// which need to *extend* a block from wherever editing already is rather than requiring an
    /// existing block to already be in progress.
    func beginBlockSelectionAtCurrentCaretIfNeeded() {
        guard !blockSelectionController.isActive else {
            return
        }
        let origin = selection?.location ?? 0
        guard let line = lineManager.line(containingCharacterAt: origin) else {
            return
        }
        let originX = caretRectService.caretRect(at: origin, allowMovingCaretToNextLineFragment: true).minX
        blockSelectionController.begin(at: BlockSelectionAnchor(lineIndex: line.index, xPosition: originX))
    }

    /// Grows or shrinks the active block selection by one row/character via the keyboard
    /// (⌃⇧←/→/↑/↓). Starts a block at the current primary caret if one isn't already active.
    func extendBlockSelection(in direction: EditorTextLayoutDirection) {
        beginBlockSelectionAtCurrentCaretIfNeeded()
        guard let active = blockSelectionController.active else {
            return
        }
        var newRow = active.lineIndex
        var newX = active.xPosition
        switch direction {
        case .up:
            newRow = visibleRow(from: active.lineIndex, step: -1)
        case .down:
            newRow = visibleRow(from: active.lineIndex, step: 1)
        case .left, .right:
            let currentIndex = layoutManager.closestIndex(toXPosition: newX, inLineAtRow: active.lineIndex)
            let newIndex = lineMovementController.location(from: currentIndex, in: direction, offset: 1) ?? currentIndex
            // At either end of the row the column stops; the next character is on another row.
            let row = lineManager.lineInfo(atRow: active.lineIndex)
            if newIndex >= row.location, newIndex <= row.location + row.length {
                newX = caretRectService.caretRect(at: newIndex, allowMovingCaretToNextLineFragment: true).minX
            }
        @unknown default:
            break
        }
        blockSelectionController.extend(to: BlockSelectionAnchor(lineIndex: newRow, xPosition: newX))
        applyMaterializedBlockSelection()
    }

    private func isRowHidden(_ row: Int) -> Bool {
        foldingModel.isEnabled && foldingModel.isLineHidden(lineManager.lineID(atRow: row))
    }

    /// The next row up or down that is not folded away, or `row` when there is none.
    private func visibleRow(from row: Int, step: Int) -> Int {
        var candidate = row + step
        while candidate >= 0, candidate < lineManager.lineCount {
            if !isRowHidden(candidate) { return candidate }
            candidate += step
        }
        return row
    }

    private func applyMaterializedBlockSelection() {
        let selections = blockSelectionController.materializedSelections(
            lineCount: lineManager.lineCount,
            isRowHidden: isRowHidden
        ) { [layoutManager] row, x in
            layoutManager.closestIndex(toXPosition: x, inLineAtRow: row)
        }
        guard !selections.ranges.isEmpty else {
            return
        }
        isApplyingBlockSelectionUpdate = true
        applySelectedRanges(selections.ranges, reversed: selections.reversed, primaryIndex: selections.primaryIndex)
        isApplyingBlockSelectionUpdate = false
    }
}

// MARK: - Floating Caret
extension TextInputView {
    func beginFloatingCursor(at point: CGPoint) {
        if floatingCaretView == nil, let position = closestPosition(to: point) {
            insertionPointColorBeforeFloatingBegan = insertionPointColor
            selectionOverlayController.isEnabled = false
            let caretRect = self.caretRect(for: position)
            let caretOrigin = CGPoint(x: point.x - caretRect.width / 2, y: point.y - caretRect.height / 2)
            let floatingCaretView = FloatingCaretView()
            floatingCaretView.backgroundColor = insertionPointColorBeforeFloatingBegan
            floatingCaretView.frame = CGRect(origin: caretOrigin, size: caretRect.size)
            addSubview(floatingCaretView)
            self.floatingCaretView = floatingCaretView
            delegate?.textInputViewDidBeginFloatingCursor(self)
        }
    }

    func updateFloatingCursor(at point: CGPoint) {
        if let floatingCaretView = floatingCaretView {
            let caretSize = floatingCaretView.frame.size
            let caretOrigin = CGPoint(x: point.x - caretSize.width / 2, y: point.y - caretSize.height / 2)
            floatingCaretView.frame = CGRect(origin: caretOrigin, size: caretSize)
        }
    }

    func endFloatingCursor() {
        if isEditing {
            selectionOverlayController.isEnabled = true
            selectionOverlayController.updateLayout()
        }
        floatingCaretView?.removeFromSuperview()
        floatingCaretView = nil
        delegate?.textInputViewDidEndFloatingCursor(self)
    }
}

// MARK: - Rects
extension TextInputView {
    func caretRect(for position: EditorTextPosition) -> CGRect {
        guard let indexedPosition = position as? IndexedPosition else {
            return .zero
        }
        return caretRectService.caretRect(at: indexedPosition.index, allowMovingCaretToNextLineFragment: true)
    }

    func caretRect(at location: Int) -> CGRect {
        caretRectService.caretRect(at: location, allowMovingCaretToNextLineFragment: true)
    }

    func firstRect(for range: EditorTextRange) -> CGRect {
        guard let indexedRange = range as? IndexedRange else {
            return .zero
        }
        return layoutManager.firstRect(for: indexedRange.range)
    }
}

// MARK: - Editing
extension TextInputView {
    func insertText(_ text: String) {
        let preparedText = prepareTextForInsertion(text)
        let wasInsertingTypedText = isInsertingTypedText
        isInsertingTypedText = imeMarkedRange == nil
        defer { isInsertingTypedText = wasInsertingTypedText }
        let traceEnabled = EditorPerformanceTrace.shared.isEnabled
        let insertStart = traceEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        KeystrokeBudgetMetrics.observerPending = traceEnabled
        isRestoringPreviouslyDeletedText = hasDeletedTextWithPendingLayoutSubviews
        hasDeletedTextWithPendingLayoutSubviews = false
        defer {
            isRestoringPreviouslyDeletedText = false
            if imeMarkedRange == nil {
                if traceEnabled {
                    let seconds = Double(DispatchTime.now().uptimeNanoseconds &- insertStart) / 1_000_000_000
                    EditorPerformanceTrace.shared.record(.untilTypingObserver, seconds: seconds)
                    let nextDrawableCount = KeystrokeBudgetMetrics.consumeNextDrawableBeforeObserverCount()
                    EditorPerformanceTrace.shared.recordCount(.metalWaits, count: 0)
                    // `.syncHighlightLines` is recorded where the lines are highlighted. It used to be
                    // re-recorded here as the running sum, which doubled it on every keystroke and
                    // trapped on overflow after about 63 inserts while tracing stayed enabled.
                    EditorPerformanceTrace.shared.recordCount(.metalPresents, count: nextDrawableCount)
                }
                KeystrokeBudgetMetrics.observerPending = false
                onTypingEvent?(.inserted(text))
            }
        }
        if let markedRanges = multiCaretMarkedRanges {
            replaceRangesAtAllSelections(markedRanges.map { ($0, preparedText) }, isolatedUndo: false)
            return
        }
        if multiSelectionController.hasMultipleSelections {
            if LineEnding(symbol: text) != nil {
                insertLineBreakAtAllSelections()
            } else {
                insertTextAtAllSelections(preparedText)
            }
            return
        }
        // If there is no marked range or selected range then we fallback to appending text to the end of our string.
        let replacementRange = imeMarkedRange ?? selection ?? NSRange(location: stringView.length, length: 0)
        guard shouldChangeText(in: replacementRange, replacementText: preparedText) else {
            isRestoringPreviouslyDeletedText = false
            return
        }
        // If we're inserting text then we can't have a marked range. However, EditorTextInput doesn't always clear the marked range
        // before calling -insertText(_:), so we do it manually. This issue can be tested by entering a backtick (`) in an empty
        // document, then pressing any arrow key (up, right, down or left) followed by the return key.
        // The backtick will remain marked unless we manually clear the marked range.
        imeMarkedRange = nil
        if LineEnding(symbol: text) != nil {
            indentController.insertLineBreak(in: replacementRange, using: lineEndings)
            setNeedsLayout()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.textInputViewDidChangeSelection(self)
            }
        } else {
            replaceText(in: replacementRange, with: preparedText)
            setNeedsLayout()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.textInputViewDidChangeSelection(self)
            }
        }
    }

    /// With a space indent, Backspace in a line's leading spaces removes back to the previous indent stop
    /// instead of one space. `nil` when the caret is not in leading spaces (or the indent uses tabs).
    private func backspaceUnindentRange(forCaretAt location: Int) -> NSRange? {
        guard case .space(let width) = indentStrategy, width > 1,
              let position = lineManager.linePosition(at: location) else { return nil }
        let column = position.column
        guard column > 0, column <= 512 else { return nil }
        let prefixRange = NSRange(location: location - column, length: column)
        guard let prefix = stringView.substring(in: prefixRange), prefix.allSatisfy({ $0 == " " }) else { return nil }
        let remainder = column % width
        let count = remainder == 0 ? width : remainder
        return NSRange(location: location - count, length: count)
    }

    func deleteBackward() {
        defer {
            onTypingEvent?(.deletedBackward)
        }
        if multiSelectionController.hasMultipleSelections {
            deleteBackwardAtAllSelections()
            return
        }
        guard let currentSelection = imeMarkedRange ?? selection else {
            return
        }
        let deleteSelection: NSRange
        if currentSelection.length == 0 {
            guard currentSelection.location > 0 else {
                return
            }
            if let unindent = backspaceUnindentRange(forCaretAt: currentSelection.location) {
                deleteSelection = unindent
            } else {
                let characterRange = stringView.rangeOfComposedCharacterSequence(at: currentSelection.location - 1)
                deleteSelection = NSRange(location: characterRange.location, length: currentSelection.location - characterRange.location)
            }
        } else {
            deleteSelection = currentSelection
        }
        // The user picked a selection's exact characters. Only a caret (or marked text) reaches further, to
        // the rest of an indent step or the closing half of a pair.
        let isExplicitSelection = imeMarkedRange == nil && currentSelection.length > 0
        let deleteRange = isExplicitSelection ? currentSelection : rangeForDeletingText(in: deleteSelection)
        // If we're deleting everything in the marked range then we clear the marked range. EditorTextInput doesn't do that for us.
        // Can be tested by entering a backtick (`) in an empty document and deleting it.
        if deleteRange == imeMarkedRange {
            imeMarkedRange = nil
        }
        guard shouldChangeText(in: deleteRange, replacementText: "") else {
            return
        }
        // Set a flag indicating that we have deleted text. This is reset in -layoutSubviews() but if this has not been reset before insertText() is called, then UIKit deleted characters prior to inserting combined characters. This happens when UIKit turns Korean characters into a single character. E.g. when typing ㅇ followed by ㅓ UIKit will perform the following operations:
        // 1. Delete ㅇ.
        // 2. Delete the character before ㅇ. I'm unsure why this is needed.
        // 3. Insert the character that was previously before ㅇ.
        // 4. Insert the ㅇ and ㅓ but combined into the single character delete ㅇ and then insert 어.
        // We can detect this case in insertText() by checking if this variable is true.
        hasDeletedTextWithPendingLayoutSubviews = true
        // Disable notifying delegate in layout subviews to prevent sending the selected range with length > 0 when deleting text. This aligns with the behavior of UITextView and was introduced to resolve issue #158: https://github.com/simonbs/Runestone/issues/158
        notifyDelegateAboutSelectionChangeInLayoutSubviews = false
        // Just before calling deleteBackward(), UIKit will set the selected range to a range of length 1, if the selected range has a length of 0.
        // In that case we want to undo to a selected range of length 0, so we construct our range here and pass it all the way to the undo operation.
        let selectedRangeAfterUndo: NSRange
        if imeMarkedRange != nil {
            // Marked text keeps the UIKit-era rule: a single deleted unit goes back as a caret after it.
            selectedRangeAfterUndo = deleteRange.length == 1
                ? NSRange(location: deleteSelection.upperBound, length: 0) : deleteSelection
        } else {
            // Undo puts back the selection that existed before the delete: a caret stays a caret (also after a
            // cluster of several UTF-16 units), a selection stays the selection.
            selectedRangeAfterUndo = currentSelection
        }
        let isDeletingMultipleCharacters = deleteSelection.length > 1
        if isDeletingMultipleCharacters {
            timedUndoManager.endUndoGrouping()
            timedUndoManager.beginUndoGrouping()
        }
        replaceText(in: deleteRange, with: "", selectedRangeAfterUndo: selectedRangeAfterUndo)
        if isDeletingMultipleCharacters {
            timedUndoManager.endUndoGrouping()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
    }

    func deleteForward() {
        if multiSelectionController.hasMultipleSelections {
            deleteForwardAtAllSelections()
            return
        }
        guard let currentSelection = imeMarkedRange ?? selection else {
            return
        }
        let range: NSRange
        if currentSelection.length == 0 {
            guard currentSelection.location < stringView.length else {
                return
            }
            range = stringView.rangeOfComposedCharacterSequence(at: currentSelection.location)
        } else {
            range = currentSelection
        }
        if currentSelection.length > 0 {
            replaceAsOwnUndoStep(range, withText: "")
        } else {
            replace(IndexedRange(range), withText: "")
        }
    }

    /// ⌥⌫ and ⌥⌦ at every caret. As in every other delete, a selection is removed as it is.
    func deleteWord(backward: Bool) {
        let selections = selectedRanges
        let deletions = selections.map { range -> NSRange in
            guard range.length == 0,
                  let boundary = caretStopLocation(.word, from: range.location, direction: backward ? .backward : .forward) else {
                return range
            }
            let word = NSRange(location: min(boundary, range.location), length: abs(boundary - range.location))
            return backward ? includingTrailingPairComponent(word) : word
        }
        guard deletions.contains(where: { $0.length > 0 }) else {
            return
        }
        // Carets in one word reach the same boundary; the word is deleted once.
        if replaceRangesAtAllSelections(MultiSelectionController.normalize(deletions).map { ($0, "") }) {
            onTypingEvent?(.deletedBackward)
        }
    }


    func replace(_ range: EditorTextRange, withText text: String) {
        let preparedText = prepareTextForInsertion(text)
        guard let indexedRange = range as? IndexedRange else {
            return
        }
        let snapped = snappingToScalarBoundaries(indexedRange.range.nonNegativeLength)
        guard shouldChangeText(in: snapped, replacementText: preparedText) else {
            return
        }
        replaceText(in: snapped, with: preparedText)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
    }

    func replaceText(in batchReplaceSet: BatchReplaceSet) {
        guard !batchReplaceSet.replacements.isEmpty else {
            return
        }
        let composition = compositionSurviving(batchReplaceSet.replacements.map {
            ($0.range.nonNegativeLength, ($0.text as NSString).length)
        })
        var oldLinePosition: LinePosition?
        if let oldSelectedRange = selection {
            oldLinePosition = lineManager.linePosition(at: oldSelectedRange.location)
        }
        let textEditHelper = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: lineEndings)
        multiSelectionController.clearHistory()
        let application = textEditHelper.apply(batchReplaceSet)
        if !inlayHints.isEmpty { inlayHints = [] }
        if !supplementaryInlayHints.isEmpty { supplementaryInlayHints = [] }
        registerBatchUndo(inverseReplacements: application.inverseReplacements)
        // The edits went straight to the string and line tree, so the syntax tree and the typeset
        // lines of the touched lines describe the old text: a highlight computed from them would
        // paint ranges that no longer fit the line. Drop those and reparse. Lines the batch did
        // not touch keep their text and colors on screen until the parse recolors them; dropping
        // them too drew every visible line in the default color and size until it landed.
        if application.structureRebuilt {
            lineControllerStorage.removeAllLineControllers()
            contentSizeService.reset()
            foldingModel.discardAfterLineIndexRebuild()
        }
        let touchedLineIDs = application.touchedLineIDs
        let droppedLineIDs = application.structureRebuilt
            ? []
            : lineControllerStorage.removeLineControllersAfterBatchEdit(touching: touchedLineIDs)
        for lineID in touchedLineIDs.union(droppedLineIDs) {
            contentSizeService.removeLine(withID: lineID)
        }
        contentSizeService.invalidateContentSize()
        layoutManager.setNeedsLayout()
        setNeedsLayout()
        contentSizeService.invalidateContentSize()
        gutterWidthService.invalidateLineNumberWidth()
        startFullParse()
        // Report each replacement like a single keystroke reports its edit, before the
        // coalescing change notification below. Without this a batch replace looks like an
        // untracked whole-document change downstream: intelligence adapters emit a full
        // snapshot event and language servers receive the entire text instead of the ranges.
        for edit in application.appliedEdits {
            delegate?.textInputView(self, didChangeContent: TextContentChange(
                range: edit.range,
                replacementText: edit.text,
                start: TextLocation(edit.start),
                oldEnd: TextLocation(edit.oldEnd),
                lspStart: TextLocation(edit.lspStart),
                lspOldEnd: TextLocation(edit.lspOldEnd)
            ))
        }
        delegate?.textInputViewDidChange(self)
        if let oldLinePosition = oldLinePosition {
            // By restoring the selected range using the old line position we can better preserve the old selected language.
            moveCaret(to: oldLinePosition)
        }
        if let composition {
            restoreComposition(composition)
            applySelectedRanges(composition.selections, primaryIndex: composition.primaryIndex)
        }
    }

    func text(in range: EditorTextRange) -> String? {
        if let indexedRange = range as? IndexedRange {
            return text(in: indexedRange.range.nonNegativeLength)
        } else {
            return nil
        }
    }

    func text(in range: NSRange) -> String? {
        stringView.substring(in: range)
    }

    /// `inverseReplacements` is a delta list (range + old text, sized to what was edited) rather
    /// than a full-document snapshot — undoing replays it through `replaceText(in:)`, which
    /// computes its own inverse in turn, so redo/undo/redo... never holds more than one edit's
    /// worth of text per step, regardless of document size. See PERFORMANCE_AUDIT.md Phase 2 #7.
    private func registerBatchUndo(inverseReplacements: [BatchReplaceSet.Replacement]) {
        let isNestedInUndoOrRedo = timedUndoManager.isUndoing || timedUndoManager.isRedoing
        if !isNestedInUndoOrRedo {
            timedUndoManager.endUndoGrouping()
            timedUndoManager.beginUndoGrouping()
            timedUndoManager.setActionName(L10n.Undo.ActionName.replaceAll)
        }
        let selectionsAfterUndo = multiSelectionController.current
        timedUndoManager.registerUndo(withTarget: self) { textInputView in
            textInputView.replaceText(in: BatchReplaceSet(replacements: inverseReplacements))
            if !selectionsAfterUndo.ranges.isEmpty {
                textInputView.applySelections(selectionsAfterUndo, notifyDelegate: true)
            }
        }
        timedUndoManager.notePayloadBytes(Self.undoPayloadBytes(for: inverseReplacements))
        if !isNestedInUndoOrRedo {
            timedUndoManager.endUndoGrouping()
        }
    }

    private func rangeForDeletingText(in range: NSRange) -> NSRange {
        var resultingRange = range
        if range.length == 1, let indentRange = indentController.indentRangeInFrontOfLocation(range.upperBound) {
            resultingRange = indentRange
        } else {
            resultingRange = stringView.rangeOfComposedCharacterSequences(for: range)
        }
        return includingTrailingPairComponent(resultingRange)
    }

    /// `range`, plus the closing half of a pair that follows it when `range` is the pair's opening half.
    private func includingTrailingPairComponent(_ range: NSRange) -> NSRange {
        guard characterPairTrailingComponentDeletionMode == .immediatelyFollowingLeadingComponent,
              range.length > 0, range.length <= maximumLeadingCharacterPairComponentLength,
              let deletedText = stringView.substring(in: range),
              let characterPair = characterPairs.first(where: { $0.leading == deletedText }) else {
            return range
        }
        let trailingRange = NSRange(location: range.upperBound, length: characterPair.trailing.utf16.count)
        guard stringView.substring(in: trailingRange) == characterPair.trailing else {
            return range
        }
        return NSRange(location: range.location, length: trailingRange.upperBound - range.location)
    }

    func replaceText(in range: NSRange,
                             with newString: String,
                             selectedRangeAfterUndo: NSRange? = nil,
                             selectedRangesAfterUndo: [NSRange]? = nil,
                             primaryIndexAfterUndo: Int = 0,
                             undoActionName: String = L10n.Undo.ActionName.typing,
                             updateSelection: Bool = true) {
        let range = snappingToScalarBoundaries(range)
        let nsNewString = newString as NSString
        let composition = compositionSurviving([(range, nsNewString.length)])
        lastReplaceEditRange = range
        lastReplaceNewString = newString
        indentController.enterScanCache?.textWillChange(from: range.location)
        let currentText = text(in: range) ?? ""
        let newRange = NSRange(location: range.location, length: nsNewString.length)
        multiSelectionController.clearHistory()
        EditorPerformanceTrace.shared.measure(.undo) {
            addUndoOperation(replacing: newRange,
                             withText: currentText,
                             selectedRangeAfterUndo: selectedRangeAfterUndo,
                             selectedRangesAfterUndo: selectedRangesAfterUndo,
                             primaryIndexAfterUndo: primaryIndexAfterUndo,
                             actionName: undoActionName)
        }
        // Markers, decorations and line backgrounds only move when a line break is added or
        // removed. The change stripe also marks a line whose text changed, so it describes every
        // edit. Either way the description is a few line-manager lookups, however many spans there are.
        var markerEdit: GutterLineMarkerEdit?
        let lineCountBeforeEdit = lineManager.lineCount
        let tracksStripe = layoutManager.showsGutterChangeStripe
        let followsLineBreaks = layoutManager.hasLineMarkers || layoutManager.hasGutterDecorations
            || layoutManager.hasLineBackgrounds || layoutManager.hasCodeVision
        let describesEdit = tracksStripe || layoutManager.hasGutterAnnotations || followsLineBreaks
        let hasLineBreak = describesEdit
            ? Self.containsLineBreak(newString) || Self.containsLineBreak(currentText)
            : false
        if tracksStripe || layoutManager.hasGutterAnnotations || (followsLineBreaks && hasLineBreak) {
            let lastRow = max(lineCountBeforeEdit - 1, 0)
            let startRow = lineManager.row(containingCharacterAt: range.location) ?? lastRow
            let endRow = max(lineManager.row(containingCharacterAt: range.upperBound) ?? lastRow, startRow)
            markerEdit = GutterLineMarkerEdit(
                startRow: startRow,
                removedRows: endRow - startRow,
                lineDelta: 0,
                startsAtLineStart: lineManager.location(ofRow: startRow) == range.location,
                endsAtLineStart: endRow > startRow && lineManager.location(ofRow: endRow) == range.upperBound,
                isInsertion: range.length == 0,
                insertedTextEndsWithLineBreak: newString.last?.isNewline ?? false
            )
        }
        let textEditHelper = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: lineEndings)
        let textEditResult = EditorPerformanceTrace.shared.measure(.textMutation) {
            textEditHelper.replaceText(in: range, with: newString)
        }
        // The caret sits at the end of the inserted text, which is past the length the buffer
        // had a moment ago. Snap it after the mutation so that offset is measured in the new text.
        EditorPerformanceTrace.shared.measure(.caret) {
            if updateSelection {
                // An edit elsewhere leaves the caret in the text being composed.
                let caret = composition?.selections[composition?.primaryIndex ?? 0]
                _selectedRange = sanitizedSelection(caret ?? NSRange(location: newRange.upperBound, length: 0))
                if !isApplyingMultipleSelectionUpdate {
                    setSingleSelection(_selectedRange)
                }
            }
        }
        if !inlayHints.isEmpty || !supplementaryInlayHints.isEmpty {
            rebasingInlayOffsets = true
            inlayHints = InlayHintIndex.applyingEdit(to: inlayHints, range: range, replacementLength: nsNewString.length)
            supplementaryInlayHints = InlayHintIndex.applyingEdit(to: supplementaryInlayHints, range: range, replacementLength: nsNewString.length)
            rebasingInlayOffsets = false
            inlayHintsDidChange(editedLines: textEditResult.lineChangeSet.editedLines)
        }
        lineMovementController.forgetGoals()
        let textChange = textEditResult.textChange
        let lineChangeSet = textEditResult.lineChangeSet
        if var markerEdit {
            markerEdit.lineDelta = lineManager.lineCount - lineCountBeforeEdit
            if layoutManager.hasLineMarkers, hasLineBreak {
                layoutManager.applyLineMarkerEdit(markerEdit)
            }
            if layoutManager.hasGutterAnnotations {
                layoutManager.applyGutterAnnotationEdit(markerEdit)
            }
            if tracksStripe {
                layoutManager.applyGutterChangeEdit(markerEdit)
            }
            if layoutManager.hasGutterDecorations, hasLineBreak {
                layoutManager.applyGutterDecorationEdit(markerEdit)
            }
            if layoutManager.hasLineBackgrounds, hasLineBreak {
                layoutManager.applyLineBackgroundEdit(markerEdit)
            }
            if layoutManager.hasCodeVision, hasLineBreak {
                layoutManager.applyCodeVisionEdit(markerEdit)
            }
        }
        semanticHighlights.applyEdit(range: range, newLength: nsNewString.length)
        diagnosticEmphasisController.applyEdit(range: range, newLength: nsNewString.length)
        let languageModeLineChangeSet = EditorPerformanceTrace.shared.measure(.incrementalParse) {
            languageMode.textDidChange(textChange)
        }
        lineChangeSet.union(with: languageModeLineChangeSet)
        // Always recorded: a color-shifted keystroke skips tree-sitter and relies on the
        // post-parse recolor, and the tree diff does not report text changed inside a leaf.
        noteRowsNeedingSyntaxColor(lineChangeSet)
        noteMinimapEdit(lineChangeSet)
        // The caret moved before the text did, so Focus Mode resolved its ranges against the old
        // text. The edited line is painted right below; with the old ranges its new characters are
        // dimmed for one frame, which reads as the paragraph flashing on every keystroke.
        // A multi-caret batch (`updateSelection: false`) edits once per caret and then assigns the
        // new carets through `applySelectedRanges`, which refreshes the ranges. Refreshing here as
        // well resolves every caret on every edit: quadratic in the caret count.
        if updateSelection || !multiSelectionController.hasMultipleSelections {
            focusModeController.updateFocusedRanges(for: selectedRanges)
        }
        EditorPerformanceTrace.shared.measure(.visibleLayout) {
            applyLineChangesToLayoutManager(lineChangeSet)
        }
        if let composition {
            restoreComposition(composition)
            if updateSelection, composition.selections.count > 1 {
                applySelectedRanges(composition.selections, primaryIndex: composition.primaryIndex, notifyDelegate: false)
            }
        }
        if updateSelection {
            // The caret was assigned before the text changed, so the notification from
            // `_selectedRange.didSet` described the word under the caret in the old text.
            occurrenceHighlightController.selectionDidChange(
                selectedRange: _selectedRange,
                isMultiCaret: isMultiCursorActive
            )
        }
        EditorPerformanceTrace.shared.measure(.incrementalParse) {
            restartSyntaxParseAfterCancelledEdit()
        }
        if languageMode.isSyntaxTreeReady, languageMode is TreeSitterInternalLanguageMode {
            // The keystroke was parsed synchronously (`PenumbraSyncKeystrokeParse`), so no
            // background parse will finish and rescan the rows it noted. Only those rows are walked.
            methodSeparatorController.recomputeAfterParse(changedRows: nil)
        }
        let updatedTextEditResult = TextEditResult(textChange: textChange, lineChangeSet: lineChangeSet)
        let change = TextContentChange(
            range: range,
            replacementText: newString,
            start: TextLocation(textChange.startLinePosition),
            oldEnd: TextLocation(textChange.oldEndLinePosition),
            lspStart: TextLocation(textChange.lspStartLinePosition),
            lspOldEnd: TextLocation(textChange.lspOldEndLinePosition)
        )
        delegate?.textInputView(self, didChangeContent: change)
        if var session = snippetSession {
            if session.applyEdit(range: range, replacementLength: nsNewString.length) {
                snippetSession = session
            } else {
                snippetSession = nil
            }
        }
        // A multi-site edit reports once when its last edit has landed (its caller does), not once per site.
        if coalescedUndo == nil {
            delegate?.textInputViewDidChange(self)
        }
        if updatedTextEditResult.didAddOrRemoveLines {
            delegate?.textInputViewDidInvalidateContentSize(self)
        }
    }

    private static func containsLineBreak(_ string: String) -> Bool {
        string.utf8.contains { $0 == 0x0A || $0 == 0x0D }
    }

    /// Drops every line controller and relayouts the viewport after ``LineManager/rebuild()``.
    /// The old line ids are gone, so an incremental layout pass would keep drawing them.
    private func applyRebuiltLineIndex() {
        contentSizeService.reset()
        lineControllerStorage.removeAllLineControllers()
        foldingModel.discardAfterLineIndexRebuild()
        gutterWidthService.invalidateLineNumberWidth()
        layoutManager.relayoutVisibleFragmentsAfterLineStructureChange()
        selectionOverlayController.updateLayout()
        if foldingModel.isEnabled {
            codeFoldingManager.invalidateTreeSitterProviderForEdit(
                changedRows: nil,
                lineCount: lineManager.lineCount,
                previousLineCount: lineManager.lineCount,
                spliceRow: 0
            )
            codeFoldingManager.scheduleUpdate(full: true, afterEdit: true)
        }
        layoutManager.setNeedsLayoutLineSelection()
        layoutManager.setNeedsLayout()
        setNeedsLayout()
        scheduleDeferredLayoutIfNeeded()
    }

    private func applyLineChangesToLayoutManager(_ lineChangeSet: LineChangeSet) {
        if lineChangeSet.structureRebuilt {
            applyRebuiltLineIndex()
            return
        }
        let didAddOrRemoveLines = !lineChangeSet.insertedLines.isEmpty || !lineChangeSet.removedLines.isEmpty
        PenumbraSignposts.event(
            didAddOrRemoveLines
                ? "TextInputView.lineStructureChanged"
                : "TextInputView.lineContentChanged"
        )
        // Removing a whole line leaves the next line's text in the surviving node, so the removed
        // node's controller holds the attributes that text should keep. Read them before it goes.
        let removedLineAttributes = lineChangeSet.removedLines.count == 1
            ? lineChangeSet.removedLines.first.flatMap { lineControllerStorage[$0.id]?.attributesForMovedLine }
            : nil
        if didAddOrRemoveLines {
            contentSizeService.invalidateContentSize()
            for removedLine in lineChangeSet.removedLines {
                lineControllerStorage.removeLineController(withID: removedLine.id)
                contentSizeService.removeLine(withID: removedLine.id)
            }
        }
        let editedLineIDs = Set(lineChangeSet.editedLines.map(\.id))
        let colorShift: (utf16RangeInLine: NSRange, text: String)?
        var colorShiftAttributes: NSAttributedString?
        // Shifted colors are a guess that the post-parse recolor replaces, so they only make sense
        // while a parse is pending. After a synchronous keystroke parse the tree is current and
        // nothing would replace them.
        let parseIsPending = languageMode is TreeSitterInternalLanguageMode && !languageMode.isSyntaxTreeReady
        let newLength = (lastReplaceNewString as NSString).length
        // Enter splits the line: the first half stays this line, the rest moves to an inserted one.
        let isSplit = lineChangeSet.removedLines.isEmpty
            && !lineChangeSet.insertedLines.isEmpty
            && Self.containsLineBreak(lastReplaceNewString)
        // A split reports both halves as edited; the first one is the line the edit started in.
        let shiftedLine = isSplit
            ? lineChangeSet.editedLines.min { $0.location < $1.location }
            : lineChangeSet.editedLines.first
        if parseIsPending,
           editedLineIDs.count == 1 || isSplit,
           lineChangeSet.insertedLines.isEmpty || isSplit,
           lineChangeSet.removedLines.count <= 1,
           !(lineChangeSet.removedLines.count == 1 && Self.containsLineBreak(lastReplaceNewString)),
           let line = shiftedLine {
            let lineRange = NSRange(location: line.location, length: line.data.length)
            let totalRange = NSRange(location: line.location, length: line.data.totalLength)
            // `lineRange` is the line after the edit, so the replacement must end inside it; the
            // replaced range itself may reach past it (deleting the line's last character). A split
            // only has to start inside it.
            let replacementReach = isSplit ? 0 : newLength
            if lastReplaceEditRange.location >= lineRange.location,
               lastReplaceEditRange.location + replacementReach <= lineRange.upperBound {
                let localLocation = lastReplaceEditRange.location - lineRange.location
                if lineChangeSet.removedLines.isEmpty && !isSplit {
                    colorShift = (NSRange(location: localLocation, length: lastReplaceEditRange.length),
                                  lastReplaceNewString)
                } else if let tail = stringView.substring(in: NSRange(
                    location: lastReplaceEditRange.location,
                    length: totalRange.upperBound - lastReplaceEditRange.location
                )) {
                    // A join or a split: everything after the edit start is new text (from the
                    // removed line, or just the delimiter), and the head keeps its attributes.
                    colorShift = (NSRange(location: localLocation, length: LineController.toEnd), tail)
                    // A line removed whole at its start: the next line's text takes its place and
                    // keeps the attributes it had.
                    if localLocation == 0, !isSplit {
                        colorShiftAttributes = removedLineAttributes
                    }
                } else {
                    colorShift = nil
                }
            } else {
                colorShift = nil
            }
        } else {
            colorShift = nil
        }
        // Text inserted at the start of a line, ending in a line break, pushes that whole line into a
        // new node below the insertion (duplicate line, move line, undo of a line delete). The new
        // node has no controller, so without this it is drawn in the default font and color until
        // the parse lands. It holds the text the shifted line is showing right now.
        var seededLineIDs: Set<DocumentLineNodeID> = []
        if isSplit,
           let colorShift, colorShift.utf16RangeInLine.location == 0,
           lastReplaceEditRange.length == 0,
           lastReplaceNewString.last?.isNewline ?? false,
           let shiftedLine,
           let movedLine = lineChangeSet.insertedLines.max(by: { $0.location < $1.location }),
           let attributes = lineControllerStorage[shiftedLine.id]?.attributesForMovedLine {
            if lineControllerStorage.getOrCreateLineController(for: movedLine).adoptAttributes(from: attributes) {
                seededLineIDs.insert(movedLine.id)
            }
        }
        let preservedEdit: (lineID: DocumentLineNodeID, location: Int)? = {
            guard lineChangeSet.insertedLines.isEmpty, lineChangeSet.removedLines.isEmpty,
                  lineChangeSet.editedLines.count == 1, let line = lineChangeSet.editedLines.first,
                  lastReplaceEditRange.location >= line.location else { return nil }
            return (line.id, lastReplaceEditRange.location - line.location)
        }()
        let contentSizeBeforeEdit = contentSize
        let heightChanged = layoutManager.redisplayLines(withIDs: editedLineIDs, colorShift: colorShift,
                                                         colorShiftLineID: shiftedLine?.id,
                                                         colorShiftAttributes: colorShiftAttributes,
                                                         seededLineIDs: seededLineIDs,
                                                         preservedEdit: preservedEdit)
        if contentSize != contentSizeBeforeEdit {
            delegate?.textInputViewDidInvalidateContentSize(self)
        }
        if !didAddOrRemoveLines {
            selectionOverlayController.updateLayout()
        }
        if didAddOrRemoveLines {
            gutterWidthService.invalidateLineNumberWidth()
            if coalescedUndo != nil {
                structureRelayoutDeferred = true
            } else {
                layoutManager.relayoutVisibleFragmentsAfterLineStructureChange()
            }
            selectionOverlayController.updateLayout()
        }
        if foldingModel.isEnabled {
            let previousLineCount = lineManager.lineCount - lineChangeSet.insertedLines.count + lineChangeSet.removedLines.count
            let spliceRow = lineChangeSet.spliceRow ?? 0
            let delta = lineChangeSet.insertedLines.count - lineChangeSet.removedLines.count
            codeFoldingManager.invalidateTreeSitterProviderForEdit(
                changedRows: lineChangeSet.affectedRowRange(lineCount: lineManager.lineCount),
                lineCount: lineManager.lineCount,
                previousLineCount: previousLineCount,
                spliceRow: spliceRow
            )
            codeFoldingManager.applyLineDelta(at: spliceRow, delta: delta)
            if let rows = lineChangeSet.affectedRowRange(lineCount: lineManager.lineCount) {
                codeFoldingManager.scheduleUpdate(dirtyRows: rows, afterEdit: true)
            } else {
                codeFoldingManager.scheduleUpdate(full: true, afterEdit: true)
            }
        }
        // One existing line whose height did not change is already typeset and on the canvas.
        // Walking the rest of the viewport here is what made a 360-line file hitch on every character.
        let stableSingleLine = !didAddOrRemoveLines && editedLineIDs.count <= 1 && !heightChanged
        if stableSingleLine {
            layoutManager.clearRecentlyEditedLineIDs()
            return
        }
        layoutManager.setNeedsLayoutLineSelection()
        layoutManager.setNeedsLayout()
        setNeedsLayout()
        scheduleDeferredLayoutIfNeeded()
    }

    /// One viewport less a line, so a line of context stays visible after Page Up/Down.
    var pageScrollDistance: CGFloat {
        max(viewport.height - estimatedLineHeight, estimatedLineHeight)
    }

    /// The location `deltaY` points below (or above) the caret at `location`, at the caret's x (or `goalX`),
    /// and the x it used.
    func locationOnPage(from location: Int, deltaY: CGFloat, goalX: CGFloat?) -> (location: Int, x: CGFloat) {
        // A caret outside the laid-out area has no typesetting yet; its x would read as 0.
        layoutManager.prepareLineForDisplay(atLocation: location)
        let rect = caretRect(at: location)
        let x = goalX ?? rect.minX
        let y = rect.midY + deltaY
        let row = min(max(layoutManager.lineIndex(forYPosition: y), 0), max(lineManager.lineCount - 1, 0))
        layoutManager.prepareLineForDisplay(atLocation: lineManager.location(ofRow: row))
        let target = lineMovementController.location(
            closestToX: x - layoutManager.leadingLineSpacing, y: y - textContainerInset.top, inLineAtRow: row)
        return (target, x)
    }

    /// Brackets a batch of vertical caret moves so each caret keeps its goal column; see `LineMovementController`.
    func beginVerticalMoves(from carets: [Int]) { lineMovementController.beginVerticalMoves(from: carets) }
    func endVerticalMoves() { lineMovementController.endVerticalMoves() }

    /// Holds back caret and selection overlay layout across a multi-site edit; see
    /// `SelectionOverlayController.beginBatchedUpdates`.
    func beginBatchedSelectionOverlayUpdates() {
        selectionOverlayController.beginBatchedUpdates()
    }

    func endBatchedSelectionOverlayUpdates() {
        selectionOverlayController.endBatchedUpdates()
    }

    /// Restarts the parse a multi-site edit held back. Call it once `coalescedUndo` is closed.
    func performDeferredSyntaxParseRestart() {
        guard syntaxParseRestartDeferred, coalescedUndo == nil else { return }
        syntaxParseRestartDeferred = false
        restartSyntaxParseAfterCancelledEdit()
    }

    /// Runs the line-structure relayout a multi-site edit held back.
    func performDeferredStructureRelayout() {
        guard structureRelayoutDeferred else { return }
        structureRelayoutDeferred = false
        layoutManager.relayoutVisibleFragmentsAfterLineStructureChange()
    }

    func shouldChangeText(in range: NSRange, replacementText text: String) -> Bool {
        delegate?.textInputView(self, shouldChangeTextIn: range, replacementText: text) ?? true
    }

    private func addUndoOperation(replacing range: NSRange,
                                  withText text: String,
                                  selectedRangeAfterUndo: NSRange? = nil,
                                  selectedRangesAfterUndo: [NSRange]? = nil,
                                  primaryIndexAfterUndo: Int = 0,
                                  actionName: String = L10n.Undo.ActionName.typing) {
        if let record = coalescedUndo {
            record.inverses.append(CoalescedUndoRecord.Inverse(range: range, text: text))
            record.payloadBytes += (text as NSString).length * 2
            record.actionName = actionName
            return
        }
        let oldSelectedRange = selectedRangeAfterUndo ?? selection
        // The anchor says which end of the restored selection moves; it belongs to the current selection only.
        let oldAnchor = selectedRangeAfterUndo == nil || selectedRangeAfterUndo == selection ? selectionAnchor : nil
        // An edit that names no restore target while several carets are active (a programmatic replace,
        // a completion) must put the whole set back, not just the primary caret.
        var selectionsAfterUndo = selectedRangesAfterUndo.map { selectionsToRestore($0, primaryIndex: primaryIndexAfterUndo) }
        if selectionsAfterUndo == nil, selectedRangeAfterUndo == nil, multiSelectionController.hasMultipleSelections {
            selectionsAfterUndo = multiSelectionController.current
        }
        if caretsAfterMultiCaretTyping != nil {
            // Back to one caret: what is typed there is not part of the step typed at all of them.
            caretsAfterMultiCaretTyping = nil
            if !timedUndoManager.isUndoing, !timedUndoManager.isRedoing {
                timedUndoManager.endUndoGrouping()
            }
        }
        timedUndoManager.beginUndoGrouping()
        timedUndoManager.setActionName(actionName)
        timedUndoManager.registerUndo(withTarget: self) { textInputView in
            textInputView.imeMarkedRange = nil
            textInputView.replaceText(in: range, with: text)
            // A multi-range restore target (captured once, before a whole batch of edits) takes
            // priority over the single-range one: every edit within a multi-caret/block batch
            // registers its own undo step with the *same* pre-batch set, so however many of them
            // the grouped undo replays, the caret set that lands is that same full pre-batch set —
            // not just the primary caret, which is what a single `NSRange` restore would collapse to.
            if let selectionsAfterUndo, !selectionsAfterUndo.ranges.isEmpty {
                textInputView.restoreSelections(selectionsAfterUndo)
            } else {
                if let oldAnchor { textInputView.selectionAnchor = oldAnchor }
                textInputView.selection = oldSelectedRange
            }
        }
        timedUndoManager.notePayloadBytes((text as NSString).length * 2)
    }

    private static func undoPayloadBytes(for replacements: [BatchReplaceSet.Replacement]) -> Int {
        replacements.reduce(0) { $0 + ($1.text as NSString).length * 2 }
    }

    func prepareTextForInsertion(_ text: String) -> String {
        // Ensure all line endings match our preferred line endings.
        var preparedText = text
        let lineEndingsToReplace: [LineEnding] = [.crlf, .cr, .lf].filter { $0 != lineEndings }
        for lineEnding in lineEndingsToReplace {
            preparedText = preparedText.replacing(lineEnding.symbol, with: lineEndings.symbol)
        }
        return preparedText
    }

    /// Replaces `explicitRanges` (defaulting to the current selections) with `text` at every
    /// site, in one undo group. `explicitRanges`, when given, is purely which ranges get edited —
    /// undo still restores the real pre-edit *selections*, not those ranges, since a caller like
    /// `replaceAtAllSelections(relativeStartOffset:length:with:)` derives them from the selections
    /// rather than using the selections themselves as the edit ranges.
    /// One caret's share of a typed character that a character pair shapes: what replaces its
    /// range (nil leaves the text alone, as when typing over a trailing component), and where its
    /// selection goes, relative to the range's start.
    struct MultiCaretInsertion: Equatable {
        var replacement: String?
        var selectionOffset: Int
        var selectionLength: Int
    }


    func insertTextAtAllSelections(_ text: String, at explicitRanges: [NSRange]? = nil) {
        let originalSelections = multiSelectionController.selections
        let editRanges = (explicitRanges ?? originalSelections).sorted { $0.location > $1.location }
        guard !editRanges.isEmpty else {
            return
        }
        if let plans = planMultiCaretInsertion?(text, editRanges) {
            guard plans.count == editRanges.count else {
                return
            }
            applyMultiCaretInsertions(plans, at: editRanges, originalSelections: originalSelections)
            caretsAfterMultiCaretTyping = multiSelectionController.current
            return
        }
        guard editRanges.allSatisfy({ shouldChangeText(in: $0, replacementText: text) }) else {
            return
        }
        imeMarkedRange = nil
        beginMultiCaretUndoGrouping(joiningTyping: isInsertingTypedText)
        let primaryIndex = multiSelectionController.primaryIndex
        let coalescing = beginCoalescedUndo(restore: originalSelections, primaryIndex: primaryIndex)
        var newSelections = CaretShiftAccumulator()
        for range in editRanges {
            replaceText(in: range, with: text, selectedRangesAfterUndo: originalSelections, primaryIndexAfterUndo: primaryIndex, updateSelection: false)
            appendCaret(at: range.location + text.utf16.count, afterEditChangingLengthBy: text.utf16.count - range.length, to: &newSelections)
        }
        endCoalescedUndo(started: coalescing)
        if !isInsertingTypedText {
            timedUndoManager.endUndoGrouping()
        }
        // Sites were edited bottom-up; back to document order, where `primaryIndex` counts.
        applySelectedRanges(newSelections.ranges.reversed(), primaryIndex: primaryIndex, notifyDelegate: false)
        if isInsertingTypedText {
            caretsAfterMultiCaretTyping = multiSelectionController.current
        }
        setNeedsLayout()
        delegate?.textInputViewDidChange(self)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
    }

    /// Typing and deleting single characters at several carets group like they do at one: until a pause, or
    /// until the carets are somewhere else.
    private func beginMultiCaretUndoGrouping(joiningTyping: Bool) {
        if joiningTyping, let caretsAfterMultiCaretTyping, caretsAfterMultiCaretTyping == multiSelectionController.current {
            timedUndoManager.beginUndoGrouping()
        } else {
            timedUndoManager.beginIsolatedUndoGrouping()
        }
    }

    /// Inserts a language-aware line break (indentation and all — the same as the single-caret
    /// path) at every selection. `IndentController` reports the resulting per-site caret through
    /// its `shouldSelect` delegate callback (or implicitly via `replaceText`'s own default when it
    /// doesn't fire one), which lands in `_selectedRange` after each call — read that back rather
    /// than letting each iteration's single-range assignment stand, since only the very last one
    /// would otherwise survive and every other caret would be lost.
    private func insertLineBreakAtAllSelections() {
        let selections = multiSelectionController.selections.sorted { $0.location > $1.location }
        guard !selections.isEmpty else {
            return
        }
        guard selections.allSatisfy({ shouldChangeText(in: $0, replacementText: lineEndings.symbol) }) else {
            return
        }
        imeMarkedRange = nil
        // Read before the first site: each one below assigns the single selection it leaves behind.
        let primaryIndex = multiSelectionController.primaryIndex
        timedUndoManager.beginIsolatedUndoGrouping()
        pendingMultiSelectionUndoRestore = (selections, primaryIndex)
        let coalescing = beginCoalescedUndo(restore: selections, primaryIndex: primaryIndex)
        indentController.enterScanCache = EnterScanCache()
        defer { indentController.enterScanCache = nil }
        var newSelections = CaretShiftAccumulator()
        for selection in selections {
            let lengthBefore = stringView.length
            indentController.insertLineBreak(in: selection, using: lineEndings)
            // Sites are edited bottom-up, so this edit sits above every caret recorded so far
            // and shifts them all by the text it added.
            appendCaret(_selectedRange ?? NSRange(location: selection.location, length: 0),
                        afterEditChangingLengthBy: stringView.length - lengthBefore,
                        to: &newSelections)
        }
        pendingMultiSelectionUndoRestore = nil
        endCoalescedUndo(started: coalescing)
        timedUndoManager.endUndoGrouping()
        // Sites were edited bottom-up; back to document order, where `primaryIndex` counts.
        applySelectedRanges(newSelections.ranges.reversed(), primaryIndex: primaryIndex, notifyDelegate: false)
        setNeedsLayout()
        delegate?.textInputViewDidChange(self)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
    }

    /// Records the caret an edit leaves behind while a multi-site edit runs bottom-up (sites in
    /// descending document order). Every caret recorded so far sits below this edit, so the
    /// edit's net length change moves it; the new caret is already in final coordinates because
    /// nothing above it has been edited yet — the edits still to come shift it in turn.
    /// Applies one plan per range (ranges descending) as one undo step; undo brings back every
    /// original caret, and each caret ends where its own plan puts it.
    private func applyMultiCaretInsertions(_ plans: [MultiCaretInsertion], at ranges: [NSRange], originalSelections: [NSRange]) {
        imeMarkedRange = nil
        let primaryIndex = multiSelectionController.primaryIndex
        let edits = plans.contains { $0.replacement != nil }
        if edits {
            beginMultiCaretUndoGrouping(joiningTyping: true)
        }
        let coalescing = edits && beginCoalescedUndo(restore: originalSelections, primaryIndex: primaryIndex)
        var newSelections = CaretShiftAccumulator()
        for (range, plan) in zip(ranges, plans) {
            let selection = NSRange(location: range.location + plan.selectionOffset, length: plan.selectionLength)
            if let replacement = plan.replacement {
                replaceText(in: range, with: replacement, selectedRangesAfterUndo: originalSelections,
                            primaryIndexAfterUndo: primaryIndex, updateSelection: false)
                appendCaret(selection, afterEditChangingLengthBy: replacement.utf16.count - range.length, to: &newSelections)
            } else {
                appendCaret(selection, afterEditChangingLengthBy: 0, to: &newSelections)
            }
        }
        if edits {
            endCoalescedUndo(started: coalescing)
        }
        applySelectedRanges(newSelections.ranges.reversed(), primaryIndex: primaryIndex, notifyDelegate: false)
        setNeedsLayout()
        if edits {
            delegate?.textInputViewDidChange(self)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
    }

    private func appendCaret(at location: Int, afterEditChangingLengthBy delta: Int, to carets: inout CaretShiftAccumulator) {
        carets.append(NSRange(location: location, length: 0), afterEditChangingLengthBy: delta)
    }

    private func appendCaret(_ caret: NSRange, afterEditChangingLengthBy delta: Int, to carets: inout CaretShiftAccumulator) {
        carets.append(caret, afterEditChangingLengthBy: delta)
    }

    /// Pairs `lines[i]` with the i-th selection in ascending document order (top row gets the
    /// first line) and replaces each selection with its paired line — used for block-paste after
    /// a block-copy produced one line per caret, so distribution stays row-for-row rather than
    /// pasting the same text at every site.
    func insertDistributedTextAtAllSelections(_ lines: [String]) {
        let ascendingSelections = multiSelectionController.selections.sorted { $0.location < $1.location }
        guard ascendingSelections.count == lines.count else {
            return
        }
        replaceRangesAtAllSelections(Array(zip(ascendingSelections, lines)))
    }

    /// Replaces each range with its own text as one undo step and leaves a caret after each
    /// replacement, or `selectionInReplacement` (relative to its start) inside it; undo brings
    /// back the selections from before. An empty range paired with empty text only keeps its
    /// caret. The ranges must not overlap. `isolatedUndo: false` joins the open typing step, as
    /// input-method composition does.
    @discardableResult
    func replaceRangesAtAllSelections(_ replacements: [(range: NSRange, text: String)],
                                      selectionInReplacement: NSRange? = nil,
                                      isolatedUndo: Bool = true) -> Bool {
        let pairs = replacements.sorted { $0.range.location > $1.range.location }
        guard pairs.contains(where: { $0.range.length > 0 || !$0.text.isEmpty }),
              pairs.allSatisfy({ shouldChangeText(in: $0.range, replacementText: $0.text) }) else {
            return false
        }
        imeMarkedRange = nil
        if isolatedUndo {
            timedUndoManager.beginIsolatedUndoGrouping()
        } else {
            timedUndoManager.beginUndoGrouping()
        }
        let restoreRanges = selectedRanges
        let primaryIndex = multiSelectionController.primaryIndex
        let coalescing = beginCoalescedUndo(restore: restoreRanges, primaryIndex: primaryIndex)
        var newSelections = CaretShiftAccumulator()
        for (range, text) in pairs {
            let insertedLength = (text as NSString).length
            if range.length > 0 || insertedLength > 0 {
                replaceText(in: range,
                           with: text,
                           selectedRangesAfterUndo: restoreRanges,
                           primaryIndexAfterUndo: primaryIndex,
                           updateSelection: false)
            }
            let caret = selectionInReplacement.map {
                NSRange(location: range.location + min($0.location, insertedLength),
                        length: min($0.length, max(insertedLength - $0.location, 0)))
            } ?? NSRange(location: range.location + insertedLength, length: 0)
            appendCaret(caret, afterEditChangingLengthBy: insertedLength - range.length, to: &newSelections)
        }
        endCoalescedUndo(started: coalescing)
        if isolatedUndo {
            timedUndoManager.endUndoGrouping()
        }
        applySelectedRanges(newSelections.ranges.reversed(), primaryIndex: primaryIndex, notifyDelegate: false)
        setNeedsLayout()
        delegate?.textInputViewDidChange(self)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
        return true
    }

    private func deleteBackwardAtAllSelections() {
        let selections = multiSelectionController.selections.sorted { $0.location > $1.location }
        var deleteOperations: [(deleteRange: NSRange, caretLocation: Int)] = []
        // As at one caret: single characters group with the typing around them, larger deletes do not.
        var deletesSingleCharacters = true
        for selection in selections {
            if selection.length > 0 {
                deletesSingleCharacters = false
                deleteOperations.append((selection, selection.location))
                continue
            }
            guard selection.location > 0 else {
                continue
            }
            if let unindent = backspaceUnindentRange(forCaretAt: selection.location) {
                deletesSingleCharacters = deletesSingleCharacters && unindent.length == 1
                deleteOperations.append((unindent, unindent.location))
                continue
            }
            let characterRange = stringView.rangeOfComposedCharacterSequence(at: selection.location - 1)
            let deleteRange = NSRange(location: characterRange.location, length: selection.location - characterRange.location)
            deletesSingleCharacters = deletesSingleCharacters && deleteRange.length == 1
            deleteOperations.append((includingTrailingPairComponent(deleteRange), deleteRange.location))
        }
        guard !deleteOperations.isEmpty else {
            return
        }
        // Two carets in one run of indentation can both reach back to the same stop. Each keeps only what
        // is after the caret before it, so no character is deleted twice. The same goes for a caret after a
        // closer that the caret inside its pair already deletes.
        for index in deleteOperations.indices.dropLast() {
            let (range, previousEnd) = (deleteOperations[index].deleteRange, deleteOperations[index + 1].deleteRange.upperBound)
            if range.location < previousEnd {
                deleteOperations[index] = (NSRange(location: previousEnd, length: max(range.upperBound - previousEnd, 0)), previousEnd)
            }
        }
        guard deleteOperations.allSatisfy({ shouldChangeText(in: $0.deleteRange, replacementText: "") }) else {
            return
        }
        beginMultiCaretUndoGrouping(joiningTyping: deletesSingleCharacters)
        let primaryIndex = multiSelectionController.primaryIndex
        let coalescing = beginCoalescedUndo(restore: selections, primaryIndex: primaryIndex)
        var newSelections = CaretShiftAccumulator()
        for operation in deleteOperations {
            if operation.deleteRange.length > 0 {
                replaceText(in: operation.deleteRange,
                           with: "",
                           selectedRangesAfterUndo: selections,
                           primaryIndexAfterUndo: primaryIndex,
                           updateSelection: false)
            }
            appendCaret(at: operation.caretLocation, afterEditChangingLengthBy: -operation.deleteRange.length, to: &newSelections)
        }
        for selection in selections where selection.length == 0 && selection.location == 0 {
            newSelections.appendFinal(selection)
        }
        endCoalescedUndo(started: coalescing)
        if !deletesSingleCharacters {
            timedUndoManager.endUndoGrouping()
        }
        // Sites were edited bottom-up; back to document order, where `primaryIndex` counts.
        applySelectedRanges(newSelections.ranges.reversed(), primaryIndex: primaryIndex, notifyDelegate: false)
        if deletesSingleCharacters {
            caretsAfterMultiCaretTyping = multiSelectionController.current
        }
        delegate?.textInputViewDidChange(self)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
    }

    private func deleteForwardAtAllSelections() {
        let selections = multiSelectionController.selections.sorted { $0.location > $1.location }
        var newSelections = CaretShiftAccumulator()
        var deleteOperations: [(deleteRange: NSRange, caretLocation: Int)] = []
        for selection in selections {
            if selection.length > 0 {
                deleteOperations.append((selection, selection.location))
                continue
            }
            guard selection.location < stringView.length else {
                // Nothing to delete at the end of the document, but the caret stays.
                newSelections.append(selection, afterEditChangingLengthBy: 0)
                continue
            }
            let deleteRange = stringView.rangeOfComposedCharacterSequence(at: selection.location)
            deleteOperations.append((deleteRange, selection.location))
        }
        guard !deleteOperations.isEmpty else {
            return
        }
        guard deleteOperations.allSatisfy({ shouldChangeText(in: $0.deleteRange, replacementText: "") }) else {
            return
        }
        timedUndoManager.beginIsolatedUndoGrouping()
        let primaryIndex = multiSelectionController.primaryIndex
        let coalescing = beginCoalescedUndo(restore: selections, primaryIndex: primaryIndex)
        for operation in deleteOperations {
            replaceText(in: operation.deleteRange,
                       with: "",
                       selectedRangesAfterUndo: selections,
                       primaryIndexAfterUndo: primaryIndex,
                       updateSelection: false)
            appendCaret(at: operation.caretLocation, afterEditChangingLengthBy: -operation.deleteRange.length, to: &newSelections)
        }
        endCoalescedUndo(started: coalescing)
        timedUndoManager.endUndoGrouping()
        // Sites were edited bottom-up; back to document order, where `primaryIndex` counts.
        applySelectedRanges(newSelections.ranges.reversed(), primaryIndex: primaryIndex, notifyDelegate: false)
        delegate?.textInputViewDidChange(self)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.textInputViewDidChangeSelection(self)
        }
    }
}

// MARK: - Selection
extension TextInputView {
    func selectionRects(for range: EditorTextRange) -> [EditorTextSelectionRect] {
        if let indexedRange = range as? IndexedRange {
            return selectionRectService.selectionRects(in: indexedRange.range.nonNegativeLength)
        } else {
            return []
        }
    }

    private func safeSelectionRange(from range: NSRange) -> NSRange {
        let stringLength = stringView.length
        let cappedLocation = min(max(range.location, 0), stringLength)
        let cappedLength = min(max(range.length, 0), stringLength - cappedLocation)
        return NSRange(location: cappedLocation, length: cappedLength)
    }

    private func moveCaret(to linePosition: LinePosition) {
        if linePosition.row < lineManager.lineCount {
            let line = lineManager.line(atRow: linePosition.row)
            let location = line.location + min(linePosition.column, line.data.length)
            selection = NSRange(location: location, length: 0)
        } else {
            selection = nil
        }
    }

}

// MARK: - Indent and Outdent
extension TextInputView {
    func shiftLeft() {
        if multiSelectionController.hasMultipleSelections {
            shiftAllSelections(right: false)
        } else if let selection = selection {
            indentController.shiftLeft(in: selection)
        }
    }

    /// True when some selection covers text on more than one line, the case where Tab indents
    /// instead of replacing the selection.
    var selectionSpansSeveralLines: Bool {
        selectedRanges.contains { range in
            guard range.length > 0,
                  let (startLine, endLine) = lineManager.startAndEndLine(in: range) else { return false }
            return startLine.index != endLine.index
        }
    }

    func shiftRight() {
        if multiSelectionController.hasMultipleSelections {
            shiftAllSelections(right: true)
        } else if let selection = selection {
            indentController.shiftRight(in: selection)
        }
    }

    /// Multi-cursor indent/outdent. `IndentController.shiftLeft/shiftRight(in:)` reports a single
    /// aggregate resulting range for whatever it's given, which can't be decomposed back into N
    /// independent carets when several selections land on the same or adjacent lines. Since
    /// neither operation is actually language-aware (both just prepend/remove one level of
    /// `indentStrategy.string(indentLevel: 1)` per line), it's simpler and exact to reimplement
    /// them here per distinct touched row — insert/remove directly, track the resulting delta for
    /// that row, and recompute every original selection's (row, column) against it afterward.
    private func shiftAllSelections(right: Bool) {
        let originalSelections = multiSelectionController.selections
        guard !originalSelections.isEmpty else {
            return
        }
        var rows = Set<Int>()
        for range in originalSelections {
            for line in lineManager.lines(in: range) {
                rows.insert(line.index)
            }
        }
        guard !rows.isEmpty else {
            return
        }
        var boundPairs: [(start: LinePosition, end: LinePosition)] = []
        for range in originalSelections {
            guard let startPosition = lineManager.linePosition(at: range.location),
                  let endPosition = lineManager.linePosition(at: range.upperBound) else {
                return
            }
            boundPairs.append((startPosition, endPosition))
        }
        let indentString = indentController.indentStrategy.string(indentLevel: 1)
        let indentLength = indentString.utf16.count
        var deltaByRow: [Int: Int] = [:]
        let primaryIndex = multiSelectionController.primaryIndex
        timedUndoManager.beginIsolatedUndoGrouping()
        // Descending row order: an edit at one row's start never shifts the location of a row
        // above it, so rows still to be processed are unaffected by ones already done.
        for row in rows.sorted(by: >) {
            let line = lineManager.line(atRow: row)
            if right {
                replaceText(in: NSRange(location: line.location, length: 0),
                           with: indentString,
                           selectedRangesAfterUndo: originalSelections,
                           primaryIndexAfterUndo: primaryIndex,
                           updateSelection: false)
                deltaByRow[row] = indentLength
            } else {
                let lineString = stringView.substring(in: NSRange(location: line.location, length: line.data.length)) ?? ""
                if lineString.hasPrefix(indentString) {
                    replaceText(in: NSRange(location: line.location, length: indentLength),
                               with: "",
                               selectedRangesAfterUndo: originalSelections,
                               primaryIndexAfterUndo: primaryIndex,
                               updateSelection: false)
                    deltaByRow[row] = -indentLength
                } else {
                    deltaByRow[row] = 0
                }
            }
        }
        timedUndoManager.endUndoGrouping()
        var newSelections: [NSRange] = []
        for pair in boundPairs {
            guard let startLocation = adjustedLocation(forRow: pair.start.row, column: pair.start.column, deltaByRow: deltaByRow),
                  let endLocation = adjustedLocation(forRow: pair.end.row, column: pair.end.column, deltaByRow: deltaByRow) else {
                continue
            }
            newSelections.append(NSRange(location: min(startLocation, endLocation), length: abs(endLocation - startLocation)))
        }
        guard !newSelections.isEmpty else {
            return
        }
        applyMappedSelections(newSelections)
    }

    /// Maps a pre-edit (row, column) to its post-edit document offset, using the per-row delta
    /// recorded while indenting/outdenting. Line count is unaffected by these operations, so rows
    /// still line up directly; only each row's own start (and thus every column on it) may have
    /// shifted by the row's own delta.
    private func adjustedLocation(forRow row: Int, column: Int, deltaByRow: [Int: Int]) -> Int? {
        location(forRow: row, column: column + (deltaByRow[row] ?? 0))
    }

    /// Resolves a (row, column) pair — as produced by `LineManager.linePosition(at:)` — back to a
    /// document offset, clamping the column to the row's own length. Shared by the multi-cursor
    /// indent, move-line, and line (duplicate/delete/select) batch operations, which all need to
    /// reconstruct carets from pre-edit (row, column) captures once their edits are done.
    func location(forRow row: Int, column: Int) -> Int? {
        guard row >= 0, row < lineManager.lineCount else {
            return nil
        }
        let line = lineManager.line(atRow: row)
        return line.location + min(max(column, 0), line.data.length)
    }

    /// Collapses every row touched by `ranges` into ascending, strictly-contiguous row groups.
    /// A group spans rows `n...m` only when every row between is also touched or adjacent, so
    /// two carets on directly neighbouring lines merge into one group while a gap of >=1 row
    /// keeps them separate. Shared by the move-line and line (duplicate/delete) batch paths,
    /// which both apply one edit per group and then rebuild carets.
    func contiguousRowGroups(in ranges: [NSRange]) -> [ClosedRange<Int>] {
        var rows = Set<Int>()
        for range in ranges {
            for line in lineManager.lines(in: range) {
                rows.insert(line.index)
            }
        }
        var groups: [ClosedRange<Int>] = []
        for row in rows.sorted() {
            if let last = groups.last, row == last.upperBound + 1 {
                groups[groups.count - 1] = last.lowerBound...row
            } else {
                groups.append(row...row)
            }
        }
        return groups
    }
}

// MARK: - Toggle Comment
extension TextInputView {
    /// Toggles the active language's line comment (⌘/) over every row touched by the current
    /// selection(s). Comments if any touched non-blank row lacks the prefix; otherwise uncomments.
    /// Multi-caret aware, one undo step, shape mirrors `shiftAllSelections` (indent/outdent):
    /// per-row edits in descending row order (so an edit never shifts a not-yet-processed row's
    /// location), then every original caret/selection is recomputed against the per-row deltas.
    /// No-op for a language with no `lineCommentPrefix` (e.g. plain text, or a Tree-sitter
    /// language that didn't configure one).
    func toggleComment() {
        guard let commentPrefix = languageMode.lineCommentPrefix, !commentPrefix.isEmpty else {
            return
        }
        let ranges = multiSelectionController.hasMultipleSelections
            ? multiSelectionController.selections
            : selection.map { [$0] } ?? []
        guard !ranges.isEmpty else {
            return
        }
        toggleComment(in: ranges, commentPrefix: commentPrefix)
    }

    /// Toggles a block comment around every selection. See ``BlockCommentService`` for the rules.
    func toggleBlockComment() {
        guard let delimiters = languageMode.blockCommentDelimiters else {
            return
        }
        let ranges = multiSelectionController.hasMultipleSelections
            ? multiSelectionController.selections
            : selection.map { [$0] } ?? []
        guard !ranges.isEmpty else {
            return
        }
        let stringView = self.stringView
        let service = BlockCommentService(delimiters: delimiters,
                                          documentLength: stringView.length,
                                          context: { [unowned self] in self.blockCommentDelimiterContext(at: $0) },
                                          substring: { stringView.substring(in: $0) })
        guard let result = service.toggle(ranges) else {
            return
        }
        let primaryIndex = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        timedUndoManager.beginIsolatedUndoGrouping()
        // Descending order: an edit never shifts the location of one still to be applied.
        for edit in result.edits.reversed() {
            replaceText(in: edit.range,
                        with: edit.replacement,
                        selectedRangesAfterUndo: ranges,
                        primaryIndexAfterUndo: primaryIndex,
                        undoActionName: "Toggle Block Comment",
                        updateSelection: false)
        }
        timedUndoManager.endUndoGrouping()
        if result.selections.count == 1 {
            selection = result.selections[0]
            selectionAnchor = result.selections[0].location
        } else {
            applySelectedRanges(result.selections, primaryIndex: primaryIndex)
        }
    }

    /// Whether the bracket at `location` is code, not text inside a string or comment: the same
    /// classification as block-comment delimiters (syntax tree, else a bounded scan of the line).
    func isStructuralBracket(at location: Int) -> Bool {
        blockCommentDelimiterContext(at: location) == .code
    }

    /// What the block-comment delimiter at `location` is part of: the syntax tree's node there when
    /// the tree covers it, else a scan of the line up to it (strings, characters, template literals
    /// and comments that start on that line). A line longer than the scan bound counts as code, as
    /// the scan did before it knew about strings.
    func blockCommentDelimiterContext(at location: Int) -> BlockCommentService.DelimiterContext {
        if let node = syntaxNode(at: location) {
            return Self.delimiterContext(forNodeType: node.type)
        }
        guard let line = lineManager.line(containingCharacterAt: location) else {
            return .code
        }
        let lineStart = line.location
        guard location - lineStart <= 4096,
              let prefix = stringView.substring(in: NSRange(location: lineStart, length: location - lineStart)) else {
            return .code
        }
        return Self.lexicalDelimiterContext(lineBefore: prefix)
    }

    static func delimiterContext(forNodeType type: String) -> BlockCommentService.DelimiterContext {
        let type = type.lowercased()
        if type.contains("comment") {
            return .comment
        }
        let literalMarkers = ["string", "char", "template", "regex", "heredoc", "text_block", "quoted"]
        return literalMarkers.contains(where: type.contains) ? .literal : .code
    }

    /// The state at the end of `lineBefore`: inside a quoted literal or comment begun on the line.
    static func lexicalDelimiterContext(lineBefore: String) -> BlockCommentService.DelimiterContext {
        let units = Array(lineBefore.utf16)
        let slash = UInt16(ascii: "/"), star = UInt16(ascii: "*")
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit == slash, index + 1 < units.count {
                if units[index + 1] == slash {
                    return .comment
                }
                if units[index + 1] == star {
                    guard let end = CodeTextScanner.blockCommentEnd(units, from: index + 2) else {
                        return .comment
                    }
                    index = end
                    continue
                }
            }
            if unit == UInt16(ascii: "\"") || unit == UInt16(ascii: "'") || unit == UInt16(ascii: "`") {
                let end = CodeTextScanner.skipQuoted(units, from: index, quote: unit)
                if end >= units.count, !(end - 1 > index && units[end - 1] == unit && units[end - 2] != UInt16(ascii: "\\")) {
                    return .literal
                }
                index = end
                continue
            }
            index += 1
        }
        return .code
    }

    private func toggleComment(in ranges: [NSRange], commentPrefix: String) {
        var rows = Set<Int>()
        for range in ranges {
            for line in lineManager.lines(in: range) {
                rows.insert(line.index)
            }
        }
        guard !rows.isEmpty else {
            return
        }
        var boundPairs: [(start: LinePosition, end: LinePosition)] = []
        for range in ranges {
            guard let startPosition = lineManager.linePosition(at: range.location),
                  let endPosition = lineManager.linePosition(at: range.upperBound) else {
                return
            }
            boundPairs.append((startPosition, endPosition))
        }
        let service = CommentToggleService(stringView: stringView, lineManager: lineManager, commentPrefix: commentPrefix)
        let direction = service.direction(forRows: rows)
        let rowEdits = service.edits(forRows: rows, direction: direction)
        guard !rowEdits.isEmpty else {
            return
        }
        var editByRow: [Int: (editColumn: Int, delta: Int)] = [:]
        let primaryIndex = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        timedUndoManager.beginIsolatedUndoGrouping()
        // Descending row order: an edit at one row's start never shifts the location of a row
        // above it, so rows still to be processed are unaffected by ones already done.
        for edit in rowEdits.sorted(by: { $0.row > $1.row }) {
            replaceText(in: edit.range,
                       with: edit.replacement,
                       selectedRangesAfterUndo: ranges,
                       primaryIndexAfterUndo: primaryIndex,
                       undoActionName: "Toggle Comment",
                       updateSelection: false)
            editByRow[edit.row] = (edit.editColumn, edit.delta)
        }
        timedUndoManager.endUndoGrouping()
        var newSelections: [NSRange] = []
        for pair in boundPairs {
            guard let startLocation = adjustedCommentLocation(forRow: pair.start.row, column: pair.start.column, editByRow: editByRow),
                  let endLocation = adjustedCommentLocation(forRow: pair.end.row, column: pair.end.column, editByRow: editByRow) else {
                continue
            }
            newSelections.append(NSRange(location: min(startLocation, endLocation), length: abs(endLocation - startLocation)))
        }
        guard !newSelections.isEmpty else {
            return
        }
        if newSelections.count == 1 {
            selection = newSelections[0]
            selectionAnchor = newSelections[0].location
        } else {
            applyMappedSelections(newSelections)
        }
    }

    /// Maps a pre-edit (row, column) to its post-edit document offset. Unlike indent/outdent's
    /// `adjustedLocation` (whose edit always sits at column 0, so every column on the row shifts
    /// uniformly), a comment edit sits at the row's leading-whitespace boundary: a caret at or
    /// after that column shifts by the row's delta; one strictly before it (inside the leading
    /// whitespace) does not.
    private func adjustedCommentLocation(forRow row: Int, column: Int, editByRow: [Int: (editColumn: Int, delta: Int)]) -> Int? {
        guard let edit = editByRow[row] else {
            return location(forRow: row, column: column)
        }
        let adjustedColumn = column >= edit.editColumn ? column + edit.delta : column
        return location(forRow: row, column: adjustedColumn)
    }
}

// MARK: - Complete Current Statement
extension TextInputView {
    /// IntelliJ's Complete Current Statement (⇧⌘⏎). Each caret's statement is finished by
    /// ``StatementCompletionService`` (brackets closed, `;` or a `{}` body added), then a line
    /// break is inserted the way Enter would, so a `{|}` body is split and indented. One undo step.
    ///
    /// `preservingCaretInsideParens` is the popup path: the completion was just accepted with the
    /// caret already between a method's parentheses, so `;` is appended and the caret stays there.
    func completeStatement(preservingCaretInsideParens: Bool = false) {
        guard let behavior = languageMode.enterBehavior, behavior.cStyleIndent else {
            if !preservingCaretInsideParens {
                startNewLine()
            }
            return
        }
        let originalSelections = selectedRanges
        guard !originalSelections.isEmpty else {
            return
        }
        var caretByRow: [Int: Int] = [:]
        var rows = Set<Int>()
        for range in originalSelections {
            let row = lineManager.row(containingCharacterAt: range.upperBound) ?? max(lineManager.lineCount - 1, 0)
            rows.insert(row)
            if caretByRow[row] == nil {
                caretByRow[row] = range.upperBound
            }
        }
        struct Job {
            let location: Int
            let text: String
            /// Offset from `location`. Nil puts the caret at the end of the line.
            let caretFromInsertion: Int?
            /// Offset from `location` where the line break goes, when that isn't the caret.
            let lineBreakFromInsertion: Int?
            let lineEnd: Int
            let originalCaret: Int
        }
        var jobs: [Job] = []
        for row in rows.sorted() {
            let line = lineManager.lineInfo(atRow: row)
            let content = stringView.substring(in: NSRange(location: line.location, length: line.length)) ?? ""
            let preceding = precedingStatementLines(before: row, caretLine: content)
            let completion = StatementCompletionService.complete(line: content,
                                                                 precedingLines: preceding,
                                                                 extraControlKeywords: behavior.controlKeywords)
            jobs.append(Job(location: line.location + (completion?.insertionOffset ?? line.length),
                            text: completion?.appended ?? "",
                            caretFromInsertion: completion?.caretOffsetInAppended,
                            lineBreakFromInsertion: completion?.lineBreakOffsetInAppended,
                            lineEnd: line.location + line.length,
                            originalCaret: caretByRow[row] ?? line.location))
        }
        let edits = jobs.filter { !$0.text.isEmpty }
        guard edits.allSatisfy({ shouldChangeText(in: NSRange(location: $0.location, length: 0), replacementText: $0.text) }) else {
            return
        }
        let primaryIndex = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        timedUndoManager.beginIsolatedUndoGrouping()
        // Bottom-to-top, so an insertion never moves one still to be made.
        for job in edits.sorted(by: { $0.location > $1.location }) {
            replaceText(in: NSRange(location: job.location, length: 0),
                        with: job.text,
                        selectedRangesAfterUndo: originalSelections,
                        primaryIndexAfterUndo: primaryIndex,
                        undoActionName: "Complete Statement",
                        updateSelection: false)
        }
        if preservingCaretInsideParens {
            var carets: [NSRange] = []
            var shift = 0
            for job in jobs {
                let appended = (job.text as NSString).length
                let movedByThisLine = job.location <= job.originalCaret ? appended : 0
                carets.append(NSRange(location: job.originalCaret + shift + movedByThisLine, length: 0))
                shift += appended
            }
            applyMappedSelections(carets, notifyDelegate: false)
            if let primary = selection {
                selectionAnchor = primary.location
            }
            timedUndoManager.endUndoGrouping()
            return
        }
        var placed: [(caret: Int, lineBreak: Int, separates: Bool)] = []
        var shift = 0
        for job in jobs {
            let appended = (job.text as NSString).length
            let caret = job.caretFromInsertion.map { max(0, job.location + shift + $0) } ?? job.lineEnd + shift + appended
            let lineBreak = job.lineBreakFromInsertion.map { max(0, job.location + shift + $0) } ?? caret
            placed.append((caret, lineBreak, lineBreak != caret))
            shift += appended
        }
        if placed.allSatisfy({ !$0.separates }) {
            applyMappedSelections(placed.map { NSRange(location: $0.caret, length: 0) }, notifyDelegate: false)
            if let primary = selection {
                selectionAnchor = primary.location
            }
            insertText(lineEndings.symbol)
            timedUndoManager.endUndoGrouping()
            return
        }
        // The caret stays in an empty `()` while the `{}` still splits on its own line break.
        var delta = 0
        var finalCarets: [NSRange] = []
        for item in placed {
            let breakAt = item.lineBreak + delta
            let caretAt = item.caret + delta
            let lengthBefore = stringView.length
            selection = NSRange(location: breakAt, length: 0)
            insertText(lineEndings.symbol)
            if item.separates {
                finalCarets.append(NSRange(location: caretAt, length: 0))
            } else {
                finalCarets.append(selection ?? NSRange(location: breakAt, length: 0))
            }
            delta += stringView.length - lengthBefore
        }
        applySelectedRanges(finalCarets, primaryIndex: primaryIndex, notifyDelegate: false)
        if let primary = selection {
            selectionAnchor = primary.location
        }
        timedUndoManager.endUndoGrouping()
    }

    /// Lines above `row` that still belong to the caret line's statement, oldest first.
    /// At most ``StatementCompletionService/maximumLookbehindLines`` lines, read by row, so a
    /// keystroke never walks the document.
    private func precedingStatementLines(before row: Int, caretLine: String) -> [String] {
        var preceding: [String] = []
        var fragment = caretLine
        var current = row - 1
        var looked = 0
        while current >= 0, looked < StatementCompletionService.maximumLookbehindLines {
            let info = lineManager.lineInfo(atRow: current)
            let text = stringView.substring(in: NSRange(location: info.location, length: info.length)) ?? ""
            guard StatementCompletionService.attaches(previousLine: text, toFragment: fragment) else {
                break
            }
            preceding.insert(text, at: 0)
            fragment = text + "\n" + fragment
            current -= 1
            looked += 1
        }
        return preceding
    }
}

// MARK: - Move Lines
extension TextInputView {
    func moveSelectedLinesUp() {
        if multiSelectionController.hasMultipleSelections {
            moveAllSelectedLines(byOffset: -1, undoActionName: L10n.Undo.ActionName.moveLinesUp)
        } else {
            moveSelectedLine(byOffset: -1, undoActionName: L10n.Undo.ActionName.moveLinesUp)
        }
    }

    func moveSelectedLinesDown() {
        if multiSelectionController.hasMultipleSelections {
            moveAllSelectedLines(byOffset: 1, undoActionName: L10n.Undo.ActionName.moveLinesDown)
        } else {
            moveSelectedLine(byOffset: 1, undoActionName: L10n.Undo.ActionName.moveLinesDown)
        }
    }

    private func moveSelectedLine(byOffset lineOffset: Int, undoActionName: String) {
        guard let oldSelectedRange = selection else {
            return
        }
        let moveLinesService = MoveLinesService(stringView: stringView, lineManager: lineManager, lineEndingSymbol: lineEndings.symbol)
        guard let operation = moveLinesService.operationForMovingLines(in: oldSelectedRange, byOffset: lineOffset) else {
            return
        }
        timedUndoManager.endUndoGrouping()
        timedUndoManager.beginUndoGrouping()
        replaceText(in: operation.removeRange, with: "", undoActionName: undoActionName)
        replaceText(in: operation.replacementRange, with: operation.replacementString, undoActionName: undoActionName)
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        selection = operation.selectedRange
        timedUndoManager.endUndoGrouping()
    }

    /// Multi-cursor move-line. `MoveLinesService` computes one group's move as a pure row-range
    /// relocation that preserves relative row order and column offsets within the group and
    /// leaves the total document length unchanged, so every original selection's row simply
    /// becomes `row + lineOffset` afterward with its column unchanged — no per-character delta
    /// bookkeeping is needed here, unlike indent.
    ///
    /// Groups come from `contiguousRowGroups(in:)` — strictly contiguous rows. Each group
    /// also touches one row *beyond* itself — its target row, immediately above (up) or below
    /// (down) the group — but that never collides with a neighboring group's own rows as long as
    /// the two aren't directly adjacent: a gap of >=1 row always leaves at least one full row of
    /// clearance between one group's target and the next group's nearest row, in either
    /// direction. Two directly-adjacent groups (gap 0) are already merged into one by the
    /// contiguous-row grouping itself, so no extra gap tolerance is needed here.
    ///
    /// Processing order is top-to-bottom for an upward move and bottom-to-top for a downward one,
    /// so a group's target row is always still in its pre-move position when that group is
    /// processed. The whole operation aborts — leaving nothing modified, since operations are
    /// only applied after every group has been validated — if any group would run off the
    /// document edge.
    private func moveAllSelectedLines(byOffset lineOffset: Int, undoActionName: String) {
        let originalSelections = multiSelectionController.selections
        guard !originalSelections.isEmpty else {
            return
        }
        let groups = contiguousRowGroups(in: originalSelections)
        guard !groups.isEmpty else {
            return
        }
        var boundPairs: [(start: LinePosition, end: LinePosition)] = []
        for range in originalSelections {
            guard let startPosition = lineManager.linePosition(at: range.location),
                  let endPosition = lineManager.linePosition(at: range.upperBound) else {
                return
            }
            boundPairs.append((startPosition, endPosition))
        }
        let orderedGroups = lineOffset < 0
            ? groups.sorted { $0.lowerBound < $1.lowerBound }
            : groups.sorted { $0.lowerBound > $1.lowerBound }
        var operations: [MoveLinesOperation] = []
        let moveLinesService = MoveLinesService(stringView: stringView, lineManager: lineManager, lineEndingSymbol: lineEndings.symbol)
        for group in orderedGroups {
            let firstLine = lineManager.line(atRow: group.lowerBound)
            let lastLine = lineManager.line(atRow: group.upperBound)
            let groupRange = NSRange(location: firstLine.location, length: (lastLine.location + lastLine.data.length) - firstLine.location)
            guard let operation = moveLinesService.operationForMovingLines(in: groupRange, byOffset: lineOffset) else {
                // A group would run off the document edge -- abort without modifying anything.
                return
            }
            operations.append(operation)
        }
        timedUndoManager.endUndoGrouping()
        timedUndoManager.beginUndoGrouping()
        let primaryIndex = multiSelectionController.primaryIndex
        for operation in operations {
            replaceText(in: operation.removeRange,
                       with: "",
                       selectedRangesAfterUndo: originalSelections,
                       primaryIndexAfterUndo: primaryIndex,
                       undoActionName: undoActionName,
                       updateSelection: false)
            replaceText(in: operation.replacementRange,
                       with: operation.replacementString,
                       selectedRangesAfterUndo: originalSelections,
                       primaryIndexAfterUndo: primaryIndex,
                       undoActionName: undoActionName,
                       updateSelection: false)
        }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        var newSelections: [NSRange] = []
        for pair in boundPairs {
            guard let startLocation = location(forRow: pair.start.row + lineOffset, column: pair.start.column),
                  let endLocation = location(forRow: pair.end.row + lineOffset, column: pair.end.column) else {
                continue
            }
            newSelections.append(NSRange(location: min(startLocation, endLocation), length: abs(endLocation - startLocation)))
        }
        timedUndoManager.endUndoGrouping()
        guard !newSelections.isEmpty else {
            return
        }
        applyMappedSelections(newSelections)
    }
}

// MARK: - Line Operations
extension TextInputView {
    /// Snaps every selection out to the full extent of the line(s) it touches, trailing line
    /// break included (⌘L). Single-shot: because `startAndEndLine(in:)` resolves the end line
    /// from `upperBound - 1`, running it again on the resulting range reproduces that same range.
    /// Works per selection when multiple carets are active; colliding line spans are merged by
    /// `MultiSelectionController.normalize`.
    func selectLines() {
        let ranges = selectedRanges
        guard !ranges.isEmpty else {
            return
        }
        var newRanges: [NSRange] = []
        for range in ranges {
            guard let (startLine, endLine) = lineManager.startAndEndLine(in: range) else {
                continue
            }
            let location = startLine.location
            let length = endLine.location + endLine.data.totalLength - location
            newRanges.append(NSRange(location: location, length: length))
        }
        guard !newRanges.isEmpty else {
            return
        }
        pushCaretHistory()
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        applyMappedSelections(newRanges)
    }

    /// Inserts a copy of every line touched by the current selection immediately below it, in one
    /// undo step (⌘D). Each contiguous run of touched rows is copied as a block; the caret set
    /// moves onto the copy (VS Code / Sublime behaviour) — a selection at row `r` in a group ends
    /// up shifted down by that group's own height plus the combined height of every group above
    /// it. When the last line has no trailing line break the copy is prefixed with one so it
    /// still lands on its own line. Multi-caret aware; a plain caret is just the one-selection
    /// case.
    func duplicateSelectedLines() {
        let originalSelections = selectedRanges
        guard !originalSelections.isEmpty else {
            return
        }
        let groups = contiguousRowGroups(in: originalSelections)
        guard !groups.isEmpty else {
            return
        }
        var boundPairs: [(start: LinePosition, end: LinePosition)] = []
        for range in originalSelections {
            guard let startPosition = lineManager.linePosition(at: range.location),
                  let endPosition = lineManager.linePosition(at: range.upperBound) else {
                return
            }
            boundPairs.append((startPosition, endPosition))
        }
        var insertions: [(location: Int, text: String)] = []
        for group in groups {
            let firstLine = lineManager.line(atRow: group.lowerBound)
            let lastLine = lineManager.line(atRow: group.upperBound)
            let blockRange = NSRange(location: firstLine.location,
                                     length: lastLine.location + lastLine.data.totalLength - firstLine.location)
            guard let blockText = stringView.substring(in: blockRange) else {
                return
            }
            let text = lastLine.data.delimiterLength == 0 ? lineEndings.symbol + blockText : blockText
            insertions.append((location: blockRange.upperBound, text: text))
        }
        guard insertions.allSatisfy({ shouldChangeText(in: NSRange(location: $0.location, length: 0), replacementText: $0.text) }) else {
            return
        }
        timedUndoManager.beginIsolatedUndoGrouping()
        let primaryIndex = multiSelectionController.primaryIndex
        // Bottom-to-top so an earlier insertion never shifts a later one's location.
        for insertion in insertions.sorted(by: { $0.location > $1.location }) {
            replaceText(in: NSRange(location: insertion.location, length: 0),
                       with: insertion.text,
                       selectedRangesAfterUndo: originalSelections,
                       primaryIndexAfterUndo: primaryIndex,
                       undoActionName: L10n.Undo.ActionName.duplicateLines,
                       updateSelection: false)
        }
        timedUndoManager.endUndoGrouping()
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        let sortedGroups = groups.sorted { $0.lowerBound < $1.lowerBound }
        var newSelections: [NSRange] = []
        for pair in boundPairs {
            let shift = duplicateRowShift(forRow: pair.start.row, groups: sortedGroups)
            guard let startLocation = location(forRow: pair.start.row + shift, column: pair.start.column),
                  let endLocation = location(forRow: pair.end.row + shift, column: pair.end.column) else {
                continue
            }
            newSelections.append(NSRange(location: min(startLocation, endLocation), length: abs(endLocation - startLocation)))
        }
        guard !newSelections.isEmpty else {
            return
        }
        applyMappedSelections(newSelections)
    }

    /// Deletes every line touched by the current selection, in one undo step (⌘⌫). Each
    /// contiguous run of touched rows is removed as a block; each caret then lands at the start
    /// of whatever line slid up into the group's first row, column preserved and clamped, shifted
    /// up by every row deleted above it. When the block ends at a final line that has no trailing
    /// line break the preceding delimiter is swallowed too, so no blank line is left behind.
    /// Deleting the whole document leaves a single empty line with the caret at the start.
    func deleteSelectedLines() {
        let originalSelections = selectedRanges
        guard !originalSelections.isEmpty else {
            return
        }
        let groups = contiguousRowGroups(in: originalSelections)
        guard !groups.isEmpty else {
            return
        }
        var targets: [(row: Int, column: Int)] = []
        for range in originalSelections {
            guard let position = lineManager.linePosition(at: range.location) else {
                return
            }
            targets.append((position.row, position.column))
        }
        var deleteRanges: [NSRange] = []
        for group in groups {
            let firstLine = lineManager.line(atRow: group.lowerBound)
            let lastLine = lineManager.line(atRow: group.upperBound)
            var start = firstLine.location
            let end = lastLine.location + lastLine.data.totalLength
            if lastLine.data.delimiterLength == 0, group.lowerBound > 0 {
                let previousLine = lineManager.line(atRow: group.lowerBound - 1)
                start = previousLine.location + previousLine.data.length
            }
            deleteRanges.append(NSRange(location: start, length: end - start))
        }
        guard deleteRanges.allSatisfy({ shouldChangeText(in: $0, replacementText: "") }) else {
            return
        }
        timedUndoManager.beginIsolatedUndoGrouping()
        let primaryIndex = multiSelectionController.primaryIndex
        for range in deleteRanges.sorted(by: { $0.location > $1.location }) {
            replaceText(in: range,
                       with: "",
                       selectedRangesAfterUndo: originalSelections,
                       primaryIndexAfterUndo: primaryIndex,
                       undoActionName: L10n.Undo.ActionName.deleteLines,
                       updateSelection: false)
        }
        timedUndoManager.endUndoGrouping()
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        let sortedGroups = groups.sorted { $0.lowerBound < $1.lowerBound }
        let newLineCount = lineManager.lineCount
        var newSelections: [NSRange] = []
        for target in targets {
            var rowsDeletedAbove = 0
            var landingRow = target.row
            for group in sortedGroups {
                if group.contains(target.row) {
                    landingRow = group.lowerBound - rowsDeletedAbove
                    break
                }
                if group.upperBound < target.row {
                    rowsDeletedAbove += group.count
                }
            }
            let clampedRow = max(0, min(landingRow, newLineCount - 1))
            guard let caretLocation = location(forRow: clampedRow, column: target.column) else {
                continue
            }
            newSelections.append(NSRange(location: caretLocation, length: 0))
        }
        if newSelections.isEmpty {
            newSelections = [NSRange(location: 0, length: 0)]
        }
        applyMappedSelections(newSelections)
    }

    /// Downward row shift a caret at `row` receives from `duplicateSelectedLines()`: the height of
    /// its own (sorted, ascending) group plus the combined height of every group above it. `row`
    /// is guaranteed to fall inside exactly one group, since the groups are derived from the
    /// selections themselves.
    private func duplicateRowShift(forRow row: Int, groups: [ClosedRange<Int>]) -> Int {
        var cumulative = 0
        for group in groups {
            if group.contains(row) {
                return cumulative + group.count
            }
            cumulative += group.count
        }
        return cumulative
    }

    /// Inserts a new, empty (but indent-matched) line above or below every row touched by the
    /// current selection(s) (⌘⏎ / ⌘⇧⏎), one undo step. Unlike duplicate/delete, the resulting
    /// carets don't need to track the original selections' content — every caret simply lands on
    /// its own freshly inserted blank line, so this only needs row-level dedup, not the
    /// group/shift bookkeeping `duplicateSelectedLines` needs to preserve original content.
    func insertLine(above: Bool) {
        let originalSelections = selectedRanges
        guard !originalSelections.isEmpty else {
            return
        }
        var rows = Set<Int>()
        for range in originalSelections {
            for line in lineManager.lines(in: range) {
                rows.insert(line.index)
            }
        }
        guard !rows.isEmpty else {
            return
        }
        // Sorted ascending: row `sortedRows[i]` has exactly `i` new lines inserted somewhere
        // before it in the document (one per earlier row in this list), so once every edit has
        // landed its own new blank line sits at final row `row + i` (above) / `row + i + 1`
        // (below) — used below to relocate carets *after* editing, not tracked through the edits.
        let sortedRows = rows.sorted()
        struct Insertion {
            let row: Int
            let location: Int
            let text: String
            let indentUTF16Length: Int
        }
        var insertions: [Insertion] = []
        for row in sortedRows {
            let line = lineManager.line(atRow: row)
            let content = stringView.substring(in: NSRange(location: line.location, length: line.data.length)) ?? ""
            let indent = String(content.prefix { $0 == " " || $0 == "\t" })
            if above {
                let text = indent + lineEndings.symbol
                insertions.append(Insertion(row: row, location: line.location, text: text, indentUTF16Length: indent.utf16.count))
            } else if line.data.delimiterLength > 0 {
                // A delimiter already separates this line from the next — the new line's own
                // text is `indent + delimiter`, inserted right at the next line's start.
                let text = indent + lineEndings.symbol
                insertions.append(Insertion(row: row, location: line.location + line.data.totalLength, text: text, indentUTF16Length: indent.utf16.count))
            } else {
                // Last line of the document, no trailing delimiter yet — the new line needs its
                // own leading delimiter instead.
                let text = lineEndings.symbol + indent
                insertions.append(Insertion(row: row, location: line.location + line.data.length, text: text, indentUTF16Length: indent.utf16.count))
            }
        }
        guard insertions.allSatisfy({ shouldChangeText(in: NSRange(location: $0.location, length: 0), replacementText: $0.text) }) else {
            return
        }
        timedUndoManager.beginIsolatedUndoGrouping()
        let primaryIndex = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        // Bottom-to-top so an earlier (higher-location) insertion never invalidates a later
        // (lower-location) insertion's precomputed location.
        for insertion in insertions.sorted(by: { $0.location > $1.location }) {
            replaceText(in: NSRange(location: insertion.location, length: 0),
                       with: insertion.text,
                       selectedRangesAfterUndo: originalSelections,
                       primaryIndexAfterUndo: primaryIndex,
                       undoActionName: above ? "Insert Line Above" : "Insert Line Below",
                       updateSelection: false)
        }
        timedUndoManager.endUndoGrouping()
        // Relocate every caret *after* all edits have landed — row count changed, so an offset
        // computed mid-loop (like `insertion.location`) would go stale as soon as a later,
        // lower-location insertion pushed it forward. `location(forRow:column:)` re-resolves
        // against the now-fully-updated `lineManager` instead.
        var newSelections: [NSRange] = []
        for (index, insertion) in insertions.enumerated() {
            let finalRow = above ? insertion.row + index : insertion.row + index + 1
            guard let caretLocation = location(forRow: finalRow, column: insertion.indentUTF16Length) else {
                continue
            }
            newSelections.append(NSRange(location: caretLocation, length: 0))
        }
        guard !newSelections.isEmpty else {
            return
        }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        if newSelections.count == 1 {
            selection = newSelections[0]
            selectionAnchor = newSelections[0].location
        } else {
            applyMappedSelections(newSelections)
        }
    }

    /// Cycles each selection (or the word at an empty caret) through lower → UPPER → Title case.
    /// Multi-caret aware, one undo step.
    func toggleCase() {
        let originalSelections = selectedRanges
        guard !originalSelections.isEmpty else { return }

        var replacements: [(range: NSRange, text: String)] = []
        for selection in originalSelections {
            let range: NSRange?
            if selection.length > 0 {
                range = selection
            } else {
                range = SelectNextOccurrence.wordRange(
                    at: selection.location,
                    documentLength: stringView.length,
                    tokenizer: tokenizer
                )
            }
            guard let range, range.length > 0,
                  let source = stringView.substring(in: range),
                  !source.isEmpty else {
                continue
            }
            let transformed = CaseToggleService.toggled(source)
            guard transformed != source else { continue }
            replacements.append((range, transformed))
        }
        guard !replacements.isEmpty,
              replacements.allSatisfy({ shouldChangeText(in: $0.range, replacementText: $0.text) }) else {
            return
        }

        let primaryIndex = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        timedUndoManager.beginIsolatedUndoGrouping()
        for replacement in replacements.sorted(by: { $0.range.location > $1.range.location }) {
            replaceText(
                in: replacement.range,
                with: replacement.text,
                selectedRangesAfterUndo: originalSelections,
                primaryIndexAfterUndo: primaryIndex,
                undoActionName: "Toggle Case",
                updateSelection: false
            )
        }
        timedUndoManager.endUndoGrouping()
        let newSelections = replacements
            .sorted { $0.range.location < $1.range.location }
            .map { NSRange(location: $0.range.location, length: ($0.text as NSString).length) }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        applySelectedRanges(newSelections)
    }

    /// Sorts every contiguous block of rows touched by the current selection(s), independently,
    /// one undo step. A block of one row is left alone (nothing to reorder). The sorted block(s)
    /// become the new selection, since the original carets' positions no longer correspond to
    /// meaningful content after a reorder.
    func sortSelectedLines(descending: Bool) {
        reorderSelectedLines(actionName: descending ? "Sort Lines Descending" : "Sort Lines Ascending") { service, rows in
            service.sortOperation(forRows: rows, descending: descending)
        }
    }

    private func enclosingPairs(around range: NSRange) -> [EnclosingPairs.Pair] {
        EnclosingPairs.pairs(around: range, documentLength: stringView.length,
                             isStructural: { self.isStructuralBracket(at: $0) },
                             substring: { stringView.substring(in: $0) })
    }

    func selectInsidePair() {
        var changed = false
        let ranges = selectedRanges.map { range -> NSRange in
            guard let larger = EnclosingPairs.enlarged(range, pairs: enclosingPairs(around: range)) else { return range }
            changed = true
            return larger
        }
        guard changed else { return }
        let primary = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        pushCaretHistory()
        applySelectedRanges(ranges, primaryIndex: primary)
    }

    /// Removes the innermost pair around the selection with one replacement, so it is one undo step. Applies to
    /// a single selection.
    func unwrapSelection() {
        guard !multiSelectionController.hasMultipleSelections, let range = selection,
              let pair = EnclosingPairs.unwrapTarget(for: range, pairs: enclosingPairs(around: range)),
              let contents = text(in: pair.contents) else { return }
        let newSelection = range == pair.full
            ? NSRange(location: pair.open, length: pair.contents.length)
            : NSRange(location: range.location - 1, length: range.length)
        timedUndoManager.beginIsolatedUndoGrouping()
        replaceText(in: pair.full, with: contents, selectedRangeAfterUndo: range, undoActionName: "Unwrap", updateSelection: false)
        timedUndoManager.endUndoGrouping()
        applySelectedRanges([newSelection], notifyDelegate: false)
        delegate?.textInputViewDidChange(self)
    }

    func reverseSelectedLines() {
        reorderSelectedLines(actionName: "Reverse Lines") { service, rows in service.reverseOperation(forRows: rows) }
    }

    private func reorderSelectedLines(actionName: String,
                                      operation make: (LineSortService, ClosedRange<Int>) -> LineSortService.SortOperation?) {
        let originalSelections = selectedRanges
        guard !originalSelections.isEmpty else {
            return
        }
        let groups = contiguousRowGroups(in: originalSelections)
        let service = LineSortService(stringView: stringView, lineManager: lineManager, lineEndingSymbol: lineEndings.symbol)
        let operations = groups.compactMap { make(service, $0) }
        guard !operations.isEmpty,
              operations.allSatisfy({ shouldChangeText(in: $0.range, replacementText: $0.replacement) }) else {
            return
        }
        let primaryIndex = multiSelectionController.hasMultipleSelections ? multiSelectionController.primaryIndex : 0
        timedUndoManager.beginIsolatedUndoGrouping()
        // Bottom-to-top so an earlier block's replacement never shifts a later block's
        // precomputed range.
        for operation in operations.sorted(by: { $0.range.location > $1.range.location }) {
            replaceText(in: operation.range,
                       with: operation.replacement,
                       selectedRangesAfterUndo: originalSelections,
                       primaryIndexAfterUndo: primaryIndex,
                       undoActionName: actionName,
                       updateSelection: false)
        }
        timedUndoManager.endUndoGrouping()
        // Row count is unaffected by a reorder, so every group's rows still line up directly;
        // re-derive each block's final range fresh now that all edits are applied.
        var newSelections: [NSRange] = []
        for group in groups where group.upperBound < lineManager.lineCount {
            let firstLine = lineManager.line(atRow: group.lowerBound)
            let lastLine = lineManager.line(atRow: group.upperBound)
            newSelections.append(NSRange(
                location: firstLine.location,
                length: lastLine.location + lastLine.data.totalLength - firstLine.location
            ))
        }
        guard !newSelections.isEmpty else {
            return
        }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        applyMappedSelections(newSelections)
    }
}

// MARK: - Marking
extension TextInputView {
    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        applyMarkedText(markedText, selectedRange: selectedRange)
    }

    private func applyMarkedText(_ markedText: String?, selectedRange markedSelectedRange: NSRange) {
        if multiCaretMarkedRanges != nil || multiSelectionController.hasMultipleSelections {
            applyMarkedTextAtEveryCaret(markedText ?? "", selectedRange: markedSelectedRange)
            return
        }
        guard let range = imeMarkedRange ?? self.selection else {
            return
        }
        let markedText = markedText ?? ""
        guard shouldChangeText(in: range, replacementText: markedText) else {
            return
        }
        imeMarkedRange = markedText.isEmpty ? nil : NSRange(location: range.location, length: markedText.utf16.count)
        isApplyingMarkedText = true
        replaceText(in: range, with: markedText)
        isApplyingMarkedText = false
        // The selected range passed to setMarkedText(_:selectedRange:) is local to the marked range.
        let preferredSelectedRange = NSRange(location: range.location + markedSelectedRange.location, length: markedSelectedRange.length)
        _selectedRange = sanitizedSelection(safeSelectionRange(from: preferredSelectedRange))
        delegate?.textInputViewDidUpdateMarkedRange(self)
    }

    /// The same composition at every caret, like VS Code and Sublime. The primary caret's marked
    /// range is the one the input method sees and the one underlined.
    private func applyMarkedTextAtEveryCaret(_ markedText: String, selectedRange markedSelectedRange: NSRange) {
        let ranges = multiCaretMarkedRanges ?? multiSelectionController.selections
        let primaryIndex = multiSelectionController.primaryIndex
        guard replaceRangesAtAllSelections(ranges.map { ($0, markedText) },
                                           selectionInReplacement: markedSelectedRange,
                                           isolatedUndo: false) else {
            return
        }
        let length = markedText.utf16.count
        if length > 0 {
            var shift = 0
            let marked = ranges.sorted { $0.location < $1.location }.map { range -> NSRange in
                defer { shift += length - range.length }
                return NSRange(location: range.location + shift, length: length)
            }
            imeMarkedRange = marked[min(primaryIndex, marked.count - 1)]
            multiCaretMarkedRanges = marked
        }
        delegate?.textInputViewDidUpdateMarkedRange(self)
    }

    func unmarkText() {
        imeMarkedRange = nil
        delegate?.textInputViewDidUpdateMarkedRange(self)
    }

    /// Ends a composition from the editor's side: the marked text stays as typed, and the input method forgets it.
    func endComposition() {
        guard imeMarkedRange != nil else { return }
        unmarkText()
        inputContext?.discardMarkedText()
    }

    /// Where a composition and the selections are once edits made around it have landed.
    private struct SurvivingComposition {
        var marked: NSRange
        var multiCaretMarked: [NSRange]?
        var selections: [NSRange]
        var primaryIndex: Int
    }

    /// Call before `edits` (non-overlapping, in the current text) change the text. Edits outside the marked text
    /// move it, or the input method would replace the wrong characters when it commits. An edit that touches the
    /// marked text itself ends the composition. `nil` when no composition is left to follow the edits.
    private func compositionSurviving(_ edits: [(range: NSRange, newLength: Int)]) -> SurvivingComposition? {
        guard let marked = imeMarkedRange, !isApplyingMarkedText else { return nil }
        let everyMarked = multiCaretMarkedRanges ?? [marked]
        let touchesMarkedText = edits.contains { edit in
            everyMarked.contains { edit.range.upperBound > $0.location && edit.range.location < $0.upperBound }
        }
        guard !touchesMarkedText else {
            endComposition()
            return nil
        }
        func moved(_ range: NSRange) -> NSRange {
            let delta = edits.reduce(0) { $1.range.upperBound <= range.location ? $0 + $1.newLength - $1.range.length : $0 }
            return NSRange(location: range.location + delta, length: range.length)
        }
        // A selection inside marked text moves with it; at its end, an insertion right there must not push it away.
        let selections = selectedRanges.map { selection -> NSRange in
            guard let home = everyMarked.first(where: { $0.location <= selection.location && selection.upperBound <= $0.upperBound }) else {
                return moved(selection)
            }
            return NSRange(location: moved(home).location + selection.location - home.location, length: selection.length)
        }
        guard !selections.isEmpty else { return nil }
        return SurvivingComposition(marked: moved(marked), multiCaretMarked: multiCaretMarkedRanges?.map(moved),
                                    selections: selections,
                                    primaryIndex: min(multiSelectionController.primaryIndex, selections.count - 1))
    }

    private func restoreComposition(_ composition: SurvivingComposition) {
        imeMarkedRange = composition.marked
        multiCaretMarkedRanges = composition.multiCaretMarked
    }
}

// MARK: - Ranges and Positions
extension TextInputView {
    func position(within range: EditorTextRange, farthestIn direction: EditorTextLayoutDirection) -> EditorTextPosition? {
        // This implementation seems to match the behavior of UITextView.
        guard let indexedRange = range as? IndexedRange else {
            return nil
        }
        switch direction {
        case .left, .up:
            return IndexedPosition(index: indexedRange.range.lowerBound)
        case .right, .down:
            return IndexedPosition(index: indexedRange.range.upperBound)
        @unknown default:
            return nil
        }
    }

    func position(from position: EditorTextPosition, in direction: EditorTextLayoutDirection, offset: Int) -> EditorTextPosition? {
        guard let indexedPosition = position as? IndexedPosition else {
            return nil
        }
        guard let newLocation = lineMovementController.location(from: indexedPosition.index, in: direction, offset: offset) else {
            return nil
        }
        return IndexedPosition(index: newLocation)
    }

    func characterRange(byExtending position: EditorTextPosition, in direction: EditorTextLayoutDirection) -> EditorTextRange? {
        // This implementation seems to match the behavior of UITextView.
        guard let indexedPosition = position as? IndexedPosition else {
            return nil
        }
        switch direction {
        case .left, .up:
            let leftIndex = max(indexedPosition.index - 1, 0)
            return IndexedRange(location: leftIndex, length: indexedPosition.index - leftIndex)
        case .right, .down:
            let rightIndex = min(indexedPosition.index + 1, stringView.length)
            return IndexedRange(location: indexedPosition.index, length: rightIndex - indexedPosition.index)
        @unknown default:
            return nil
        }
    }

    func characterRange(at point: CGPoint) -> EditorTextRange? {
        guard let index = layoutManager.closestIndex(to: point) else {
            return nil
        }
        let cappedIndex = max(index - 1, 0)
        let range = stringView.rangeOfComposedCharacterSequence(at: cappedIndex)
        return IndexedRange(range)
    }

    func closestPosition(to point: CGPoint) -> EditorTextPosition? {
        if let index = layoutManager.closestIndex(to: point) {
            return IndexedPosition(index: index)
        } else {
            return nil
        }
    }

    func closestPosition(to point: CGPoint, within range: EditorTextRange) -> EditorTextPosition? {
        guard let indexedRange = range as? IndexedRange else {
            return nil
        }
        guard let index = layoutManager.closestIndex(to: point) else {
            return nil
        }
        let minimumIndex = indexedRange.range.lowerBound
        let maximumIndex = indexedRange.range.upperBound
        let cappedIndex = min(max(index, minimumIndex), maximumIndex)
        return IndexedPosition(index: cappedIndex)
    }

    func textRange(from fromPosition: EditorTextPosition, to toPosition: EditorTextPosition) -> EditorTextRange? {
        guard let fromIndexedPosition = fromPosition as? IndexedPosition, let toIndexedPosition = toPosition as? IndexedPosition else {
            return nil
        }
        let range = NSRange(location: fromIndexedPosition.index, length: toIndexedPosition.index - fromIndexedPosition.index)
        return IndexedRange(range)
    }

    func position(from position: EditorTextPosition, offset: Int) -> EditorTextPosition? {
        guard let indexedPosition = position as? IndexedPosition else {
            return nil
        }
        let newPosition = indexedPosition.index + offset
        guard newPosition >= 0 && newPosition <= stringView.length else {
            return nil
        }
        return IndexedPosition(index: newPosition)
    }

    func compare(_ position: EditorTextPosition, to other: EditorTextPosition) -> ComparisonResult {
        guard let indexedPosition = position as? IndexedPosition, let otherIndexedPosition = other as? IndexedPosition else {
            return .orderedSame
        }
        if indexedPosition.index < otherIndexedPosition.index {
            return .orderedAscending
        } else if indexedPosition.index > otherIndexedPosition.index {
            return .orderedDescending
        } else {
            return .orderedSame
        }
    }

    func offset(from: EditorTextPosition, to toPosition: EditorTextPosition) -> Int {
        if let fromPosition = from as? IndexedPosition, let toPosition = toPosition as? IndexedPosition {
            return toPosition.index - fromPosition.index
        } else {
            return 0
        }
    }
}

// MARK: - Writing Direction
extension TextInputView {
    func baseWritingDirection(for position: EditorTextPosition, in direction: EditorTextStorageDirection) -> NSWritingDirection {
        .natural
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: EditorTextRange) {}
}

// MARK: - Context Menu
extension TextInputView {
    func presentEditMenuForText(in range: NSRange) {
        editMenuController.presentEditMenu(from: self, forTextIn: range)
    }

    func showContextMenu(with event: NSEvent) {
        editMenuController.presentContextMenu(for: self, with: event)
    }

    @objc func replaceTextInSelectedHighlightedRange() {
        if let selection = selection, let highlightedRange = highlightedRange(for: selection) {
            delegate?.textInputView(self, replaceTextIn: highlightedRange)
        }
    }

    private func highlightedRange(for range: NSRange) -> HighlightedRange? {
        highlightedRanges.first { $0.range == range }
    }
}

// MARK: - TreeSitterLanguageModeDeleage
extension TextInputView: TreeSitterLanguageModeDelegate {
    nonisolated func treeSitterLanguageMode(_ languageMode: TreeSitterInternalLanguageMode, bytesAt byteIndex: ByteCount) -> TreeSitterTextProviderResult? {
        languageMode.readBytes(at: byteIndex)
    }
}

// MARK: - LineControllerStorageDelegate
extension TextInputView: @preconcurrency LineControllerStorageDelegate {
    func lineControllerStorage(_ storage: LineControllerStorage, didCreate lineController: LineController) {
        lineController.delegate = self
        lineController.constrainingWidth = layoutManager.constrainingLineWidth
        lineController.estimatedLineFragmentHeight = theme.font.totalLineHeight
        lineController.lineFragmentHeightMultiplier = lineHeightMultiplier
        lineController.tabWidth = indentController.tabWidth
        lineController.theme = theme
        lineController.lineBreakMode = lineBreakMode
        // Controllers made outside a layout pass (caret and hit-test queries) would otherwise
        // measure the line without its hints or the room of its lens until the next pass reaches it.
        if layoutManager.hasCodeVision {
            lineController.topInset = layoutManager.codeVisionStore.inset(forRow: lineController.line.index)
        }
        if !layoutManager.inlayHints.isEmpty {
            lineController.inlayHints = layoutManager.inlayHints(
                forLineAt: lineController.line.location, length: lineController.line.data.length
            )
        }
    }
}

// MARK: - LineControllerDelegate
extension TextInputView: @preconcurrency LineControllerDelegate {
    func lineSyntaxHighlighter(for lineController: LineController) -> LineSyntaxHighlighter? {
        let highlighter = languageMode.createLineSyntaxHighlighter()
        (highlighter as? TreeSitterSyntaxHighlighter)?.semanticHighlights = semanticHighlights
        return highlighter
    }

    func lineControllerDidInvalidateLineWidthDuringAsyncSyntaxHighlight(_ lineController: LineController) {
        setNeedsLayout()
        layoutManager.setNeedsLayout()
        scheduleDeferredLayoutIfNeeded()
    }

    func lineControllerDidRefreshDisplayedLineFragments(_ lineController: LineController) {
        layoutManager.refreshMetalGlyphsAfterSyntaxHighlight(for: lineController.line.id)
        scheduleDeferredLayoutIfNeeded()
    }
}

// MARK: - LayoutManagerDelegate
extension TextInputView: LayoutManagerDelegate {
    func layoutManager(_ layoutManager: LayoutManager, didProposeContentOffsetAdjustment contentOffsetAdjustment: CGPoint) {
        delegate?.textInputView(self, didProposeContentOffsetAdjustment: contentOffsetAdjustment)
    }
}

// MARK: - IndentControllerDelegate
extension TextInputView: IndentControllerDelegate {
    func indentController(_ controller: IndentController, shouldInsert text: String, in range: NSRange) {
        if let restore = pendingMultiSelectionUndoRestore {
            replaceText(in: range, with: text, selectedRangesAfterUndo: restore.ranges, primaryIndexAfterUndo: restore.primaryIndex)
        } else {
            replaceText(in: range, with: text)
        }
    }

    func indentController(_ controller: IndentController, shouldSelect range: NSRange) {
        selection = range
    }

    func indentControllerDidUpdateTabWidth(_ controller: IndentController) {
        invalidateLines()
    }
}

// MARK: - EditMenuControllerDelegate
extension TextInputView: EditMenuControllerDelegate {
    func editMenuController(_ controller: EditMenuController, caretRectAt location: Int) -> CGRect {
        caretRectService.caretRect(at: location, allowMovingCaretToNextLineFragment: false)
    }

    func editMenuControllerShouldReplaceText(_ controller: EditMenuController) {
        replaceTextInSelectedHighlightedRange()
    }

    func editMenuController(_ controller: EditMenuController, canReplaceTextIn highlightedRange: HighlightedRange) -> Bool {
        delegate?.textInputView(self, canReplaceTextIn: highlightedRange) ?? false
    }

    func editMenuController(_ controller: EditMenuController, highlightedRangeFor range: NSRange) -> HighlightedRange? {
        highlightedRange(for: range)
    }

    func selectedRange(for controller: EditMenuController) -> NSRange? {
        selection
    }

    func editMenuControllerIsEditable(_ controller: EditMenuController) -> Bool {
        delegate?.textInputViewIsEditable(self) ?? true
    }
}

// MARK: - IntelliJ-style actions
extension TextInputView {
    /// Toggles sticky column/block selection mode (⌘⇧8).
    func toggleColumnSelectionMode() {
        if blockSelectionController.isStickyModeEnabled {
            endBlockSelection()
            collapseMultiSelectionToPrimary()
        } else {
            beginBlockSelectionAtCurrentCaretIfNeeded()
            blockSelectionController.isStickyModeEnabled = true
            applyMaterializedBlockSelectionIfActive()
        }
    }

    private func applyMaterializedBlockSelectionIfActive() {
        guard blockSelectionController.isActive else { return }
        extendBlockSelection(in: .right)
        extendBlockSelection(in: .left)
    }

    // MARK: Semantic selection

    private var treeSitterLanguageMode: TreeSitterInternalLanguageMode? {
        languageMode as? TreeSitterInternalLanguageMode
    }

    func selectSyntaxSibling(forward: Bool) {
        guard let mode = treeSitterLanguageMode else { return }
        let current = selectedRanges
        // `string` rebuilds the whole document on a piece-tree buffer; the length is O(1).
        let documentLength = stringView.length
        let moved = current.map { range -> NSRange in
            guard range.location < documentLength,
                  let position = lineManager.linePosition(at: range.location),
                  let target = mode.syntaxSibling(at: position, selection: range, forward: forward),
                  target.upperBound <= documentLength,
                  allowsSyntaxSelectionMove?(range, target) != false else { return range }
            return target
        }
        guard moved != current else { return }
        let primary = multiSelectionController.primaryIndex
        pushCaretHistory()
        semanticSelectionController.invalidate()
        applySelectedRanges(moved, primaryIndex: primary)
        selectionAnchor = selection?.location
    }

    func expandSemanticSelection() {
        guard let current = selection else { return }
        pushCaretHistory()
        guard let next = semanticSelectionController.expand(from: current, candidates: { [weak self] in
            self?.semanticSelectionCandidates(for: current) ?? []
        }) else {
            return
        }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        selection = next
        selectionAnchor = next.location
    }

    func shrinkSemanticSelection() {
        guard let current = selection, let previous = semanticSelectionController.shrink(from: current) else {
            return
        }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        selection = previous
        selectionAnchor = previous.location
    }

    /// Increasing ranges that each strictly contain `current`: the word at the caret, then
    /// every enclosing syntax-node range, or word → line → paragraph → document without a tree.
    private func semanticSelectionCandidates(for current: NSRange) -> [NSRange] {
        var result: [NSRange] = []
        // Never read `string` here: on a piece-tree buffer every access materializes the document.
        let documentLength = stringView.length
        let documentRange = NSRange(location: 0, length: documentLength)

        if let word = SelectNextOccurrence.wordRange(at: current.location, documentLength: documentLength, tokenizer: tokenizer) {
            result.append(word)
        }

        // Probe from inside the current selection (its midpoint) so a zero-width query at a
        // token boundary doesn't resolve to the previous token.
        let probe = min(max(current.location + current.length / 2, current.location), max(documentLength - 1, 0))
        if let languageMode = treeSitterLanguageMode,
           let probePosition = lineManager.linePosition(at: probe),
           var node = languageMode.treeSitterNode(at: probePosition) {
            var visited = 0
            while visited < 512 {
                visited += 1
                let byteRange = node.byteRange
                let range = NSRange(location: byteRange.location.utf16Length, length: byteRange.length.utf16Length)
                if range.location <= current.location, range.upperBound >= current.upperBound, range.length > current.length {
                    result.append(range)
                }
                guard let parent = node.parent else { break }
                node = parent
            }
        } else {
            if let (startLine, endLine) = lineManager.startAndEndLine(in: current) {
                let location = startLine.location
                let length = endLine.location + endLine.data.totalLength - location
                result.append(NSRange(location: location, length: length))
            }
        }

        result.append(documentRange)
        // Trim whitespace edges (a semantic selection shouldn't start or end on a space),
        // then keep only ranges that still strictly enclose `current`; de-dup; sort ascending.
        var seen = Set<NSRange>()
        return result
            .map { trimmingWhitespace($0) }
            .filter { $0.location <= current.location && $0.upperBound >= current.upperBound && $0.length > current.length }
            .filter { seen.insert($0).inserted }
            .sorted { $0.length < $1.length }
    }

    private func trimmingWhitespace(_ range: NSRange) -> NSRange {
        var start = range.location
        var end = range.upperBound
        let whitespace = CharacterSet.whitespacesAndNewlines
        while start < end,
              let scalar = stringView.substring(in: NSRange(location: start, length: 1))?.unicodeScalars.first,
              whitespace.contains(scalar) {
            start += 1
        }
        while end > start,
              let scalar = stringView.substring(in: NSRange(location: end - 1, length: 1))?.unicodeScalars.first,
              whitespace.contains(scalar) {
            end -= 1
        }
        return NSRange(location: start, length: end - start)
    }

    // MARK: Move statement

    func moveSelectedStatements(byOffset offset: Int) {
        guard let current = selection else { return }
        let rowRange = statementRowRange(for: current) ?? fallbackRowRange(for: current)
        guard let rowRange else {
            return
        }
        let firstLine = lineManager.line(atRow: rowRange.lowerBound)
        let lastLine = lineManager.line(atRow: rowRange.upperBound)
        let statementRange = NSRange(
            location: firstLine.location,
            length: lastLine.location + lastLine.data.totalLength - firstLine.location
        )
        let service = MoveLinesService(stringView: stringView, lineManager: lineManager, lineEndingSymbol: lineEndings.symbol)
        guard let operation = service.operationForMovingLines(in: statementRange, byOffset: offset) else {
            return
        }
        let undoName = offset < 0 ? L10n.Undo.ActionName.moveStatementUp : L10n.Undo.ActionName.moveStatementDown
        timedUndoManager.endUndoGrouping()
        timedUndoManager.beginUndoGrouping()
        replaceText(in: operation.removeRange, with: "", undoActionName: undoName)
        replaceText(in: operation.replacementRange, with: operation.replacementString, undoActionName: undoName)
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        selection = operation.selectedRange
        timedUndoManager.endUndoGrouping()
    }

    private func statementRowRange(for range: NSRange) -> ClosedRange<Int>? {
        guard let languageMode = treeSitterLanguageMode,
              let position = lineManager.linePosition(at: range.location),
              let node = languageMode.treeSitterNode(at: position) else {
            return nil
        }
        return StatementRangeService().statementRowRange(around: node)
    }

    private func fallbackRowRange(for range: NSRange) -> ClosedRange<Int>? {
        guard let start = lineManager.linePosition(at: range.location),
              let end = lineManager.linePosition(at: range.upperBound) else {
            return nil
        }
        return min(start.row, end.row)...max(start.row, end.row)
    }

    // MARK: Join lines

    /// Joins lines for every caret (⌃⇧J). A single-row caret joins its line with the next; a
    /// multi-row selection joins every line it spans. Multi-caret aware, one undo step; each
    /// caret ends at its own join point.
    func joinSelectedLines() {
        let ranges = selectedRanges
        guard !ranges.isEmpty else { return }

        // How many joins each starting row needs (dedup overlapping selections, keep the max).
        var joinsByRow: [Int: Int] = [:]
        for range in ranges {
            guard let start = lineManager.linePosition(at: range.location),
                  let end = lineManager.linePosition(at: range.upperBound) else {
                continue
            }
            let lastRow = end.row == start.row ? start.row + 1 : end.row
            joinsByRow[start.row] = max(joinsByRow[start.row] ?? 0, max(1, lastRow - start.row))
        }
        guard !joinsByRow.isEmpty else { return }

        let service = JoinLinesService(stringView: stringView, lineManager: lineManager)
        timedUndoManager.endUndoGrouping()
        timedUndoManager.beginUndoGrouping()

        // Process top-to-bottom, shifting each later start row up by the joins already done
        // above it; record each caret target as (row, column) to resolve once at the end.
        var caretTargets: [(row: Int, column: Int)] = []
        var rowShift = 0
        for originalRow in joinsByRow.keys.sorted() {
            let firstRow = originalRow - rowShift
            var joinsRemaining = joinsByRow[originalRow] ?? 0
            var joinsDone = 0
            var caretColumn = 0
            while joinsRemaining > 0,
                  firstRow >= 0,
                  firstRow + 1 < lineManager.lineCount,
                  let operation = service.joinOperation(atRow: firstRow) {
                joinsRemaining -= 1
                guard shouldChangeText(in: operation.range, replacementText: operation.replacement) else {
                    break
                }
                replaceText(in: operation.range,
                           with: operation.replacement,
                           undoActionName: L10n.Undo.ActionName.joinLines,
                           updateSelection: false)
                joinsDone += 1
                caretColumn = operation.caretLocation - lineManager.line(atRow: firstRow).location
            }
            if joinsDone > 0 {
                caretTargets.append((row: firstRow, column: caretColumn))
                rowShift += joinsDone
            }
        }
        timedUndoManager.endUndoGrouping()
        guard !caretTargets.isEmpty else { return }

        let newSelections = caretTargets
            .compactMap { location(forRow: $0.row, column: $0.column) }
            .map { NSRange(location: min($0, stringView.length), length: 0) }
            .sorted { $0.location < $1.location }
        guard !newSelections.isEmpty else { return }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        if newSelections.count == 1 {
            selection = newSelections[0]
            selectionAnchor = newSelections[0].location
        } else {
            applyMappedSelections(newSelections)
        }
    }
}

// MARK: - Surround with / reindent
extension TextInputView {
    func surroundSelection(with template: SurroundTemplate) {
        guard let range = selection else { return }
        let selectedText = string.substring(with: NSRange(location: range.location, length: range.length))
        let anchorLine = lineManager.line(containingCharacterAt: range.location) ?? lineManager.line(atRow: 0)
        let anchorLineText = string.substring(with: NSRange(location: anchorLine.location, length: anchorLine.data.length))
        let indent = String(anchorLineText.prefix { $0 == " " || $0 == "\t" })
        let softTab = indentStrategy.string(indentLevel: 1)

        let nodes = SnippetParser().parse(template.body)
        let context = SnippetExpansionContext(selectedText: selectedText, softTab: softTab)
        let expansion = SnippetExpander(nodes: nodes, context: context).expand()

        let expandedLines = expansion.text.components(separatedBy: "\n")
        let reindented = expandedLines.enumerated()
            .map { index, line in index == 0 || line.isEmpty ? line : indent + line }
            .joined(separator: "\n")

        guard shouldChangeText(in: range, replacementText: reindented) else { return }
        timedUndoManager.endUndoGrouping()
        timedUndoManager.beginUndoGrouping()
        snippetSession = nil
        replaceText(in: range, with: reindented, undoActionName: L10n.Undo.ActionName.surroundWith)
        beginSnippetSession(
            expansion: expansion,
            origin: range.location,
            extraIndentPerNewline: (indent as NSString).length
        )
        timedUndoManager.endUndoGrouping()
    }

    func insertSnippet(_ expansion: SnippetExpansion, replacing range: NSRange, extraIndentPerNewline: Int = 0) {
        let text = expansion.text
        guard shouldChangeText(in: range, replacementText: text) else {
            return
        }
        snippetSession = nil
        replaceText(in: range, with: text, undoActionName: L10n.Undo.ActionName.typing)
        beginSnippetSession(expansion: expansion, origin: range.location, extraIndentPerNewline: extraIndentPerNewline)
    }

    var hasActiveSnippetSession: Bool {
        snippetSession?.isActive ?? false
    }

    @discardableResult
    func advanceSnippetSession() -> Bool {
        guard var session = snippetSession else {
            return false
        }
        applySnippetStep(session.advance())
        snippetSession = session.isActive ? session : nil
        return true
    }

    @discardableResult
    func retreatSnippetSession() -> Bool {
        guard var session = snippetSession, session.isActive else {
            return false
        }
        applySnippetStep(session.retreat())
        snippetSession = session
        return true
    }

    func cancelSnippetSession() {
        snippetSession = nil
    }

    func beginSnippetSession(expansion: SnippetExpansion, origin: Int, extraIndentPerNewline: Int = 0) {
        if let session = SnippetSession(
            expansion: expansion,
            origin: origin,
            extraIndentPerNewline: extraIndentPerNewline
        ) {
            snippetSession = session
            applySnippetStep(session.currentStep())
            return
        }
        let caretOffset: Int
        if let finalCursorOffset = expansion.finalCursorOffset {
            caretOffset = SnippetSession.mappedOffset(
                finalCursorOffset,
                in: expansion.text,
                extraIndentPerNewline: extraIndentPerNewline
            )
        } else {
            caretOffset = SnippetSession.mappedOffset(
                (expansion.text as NSString).length,
                in: expansion.text,
                extraIndentPerNewline: extraIndentPerNewline
            )
        }
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        isApplyingSnippetSelection = true
        selection = NSRange(location: min(origin + caretOffset, string.length), length: 0)
        selectionAnchor = selection?.location
        isApplyingSnippetSelection = false
    }

    private func applySnippetStep(_ step: SnippetSessionStep) {
        notifyDelegateAboutSelectionChangeInLayoutSubviews = true
        isApplyingSnippetSelection = true
        switch step {
        case .select(let ranges):
            if ranges.count == 1 {
                selection = ranges[0]
                selectionAnchor = ranges[0].location
            } else if !ranges.isEmpty {
                applySelectedRanges(ranges, notifyDelegate: true)
            }
        case .finished(let caret):
            snippetSession = nil
            selection = NSRange(location: min(caret, string.length), length: 0)
            selectionAnchor = selection?.location
        }
        isApplyingSnippetSelection = false
    }

    private func invalidateSnippetSessionIfSelectionLeftStops(_ ranges: [NSRange]) {
        guard let session = snippetSession, session.isActive else {
            return
        }
        let stops = session.currentRanges
        guard !stops.isEmpty else {
            snippetSession = nil
            return
        }
        let stillInside = ranges.allSatisfy { range in
            stops.contains { stop in
                range.location >= stop.location && range.location <= stop.location + stop.length
            }
        }
        if !stillInside {
            snippetSession = nil
        }
    }

    /// Bracket-depth reindent of the selected lines. A deliberately small non-LSP fallback:
    /// it derives each line's indent from the running `([{` / `)]}` nesting depth (quotes and
    /// comments are not tracked), so it helps C-family and JSON and leaves brace-free languages
    /// essentially untouched.
    func reindentSelectedLines() {
        guard let range = selection,
              let (startLine, endLine) = lineManager.startAndEndLine(in: range) else {
            return
        }
        let indentUnit = indentStrategy.string(indentLevel: 1)
        // Nesting depth at the start of `startLine`, from the document beginning.
        var depth = bracketDepth(in: NSRange(location: 0, length: startLine.location))
        var edits: [(range: NSRange, replacement: String)] = []
        var row = startLine.index
        let lastRow = endLine.index
        while row <= lastRow {
            let line = lineManager.line(atRow: row)
            let content = string.substring(with: NSRange(location: line.location, length: line.data.length))
            let trimmed = content.drop { $0 == " " || $0 == "\t" }
            let leadingCount = content.count - trimmed.count
            let closesFirst = trimmed.first.map { ")]}".contains($0) } ?? false
            let effectiveDepth = max(0, closesFirst ? depth - 1 : depth)
            let desiredIndent = trimmed.isEmpty ? "" : String(repeating: indentUnit, count: effectiveDepth)
            if String(content.prefix(leadingCount)) != desiredIndent {
                edits.append((NSRange(location: line.location, length: leadingCount), desiredIndent))
            }
            depth = max(0, depth + bracketDelta(in: String(trimmed)))
            row += 1
        }
        guard !edits.isEmpty else { return }
        timedUndoManager.endUndoGrouping()
        timedUndoManager.beginUndoGrouping()
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            replaceText(in: edit.range, with: edit.replacement, undoActionName: L10n.Undo.ActionName.typing, updateSelection: false)
        }
        timedUndoManager.endUndoGrouping()
        setNeedsLayout()
    }

    private func bracketDepth(in range: NSRange) -> Int {
        max(0, bracketDelta(in: string.substring(with: range)))
    }

    private func bracketDelta(in text: String) -> Int {
        var delta = 0
        for character in text {
            if "([{".contains(character) {
                delta += 1
            } else if ")]}".contains(character) {
                delta -= 1
            }
        }
        return delta
    }
}
