import Foundation
// swiftlint:disable file_length
@preconcurrency import AppKit
import CoreGraphics
import CoreText

typealias LineFragmentTree = RedBlackTree<LineFragmentNodeID, Int, LineFragmentNodeData>

protocol LineControllerDelegate: AnyObject {
    func lineSyntaxHighlighter(for lineController: LineController) -> LineSyntaxHighlighter?
    func lineControllerDidInvalidateLineWidthDuringAsyncSyntaxHighlight(_ lineController: LineController)
    /// Async syntax highlighting finished and `lineFragment` data was refreshed. Metal must
    /// re-extract glyph colours; the CG path only needs `setNeedsDisplay`.
    func lineControllerDidRefreshDisplayedLineFragments(_ lineController: LineController)
}

final class LineController: @unchecked Sendable {
    private enum TypesetAmount {
        case inRect(CGRect)
        case toLocation(Int)
    }

    /// Past this many UTF-16 units the line is typeset as a window around the caret or the viewport.
    /// Copying and walking a million-character line on every keystroke and scroll is what made a
    /// single JSON line take tens of milliseconds to type and a second to jump.
    private static let longLineThreshold = 12_000
    private static let longLineWindowCap = 80_000

    weak var delegate: LineControllerDelegate?
    let line: DocumentLineNode
    var lineFragmentHeightMultiplier: CGFloat = 1 {
        didSet {
            if lineFragmentHeightMultiplier != oldValue {
                typesetter.lineFragmentHeightMultiplier = lineFragmentHeightMultiplier
            }
        }
    }
    var theme: Theme = DefaultTheme.placeholder {
        didSet {
            syntaxHighlighter?.theme = theme
            applyThemeToAllLineFragmentControllers()
        }
    }
    var estimatedLineFragmentHeight: CGFloat = 15
    var tabWidth: CGFloat = 10
    /// The width LayoutManager assigned (the wrap width, or 10,000 pt when wrapping is off).
    /// A very long line is typeset narrower than this, at the viewport, so the getter stays at the
    /// assigned width: layout compares it to decide whether a frame can skip the line.
    var constrainingWidth: CGFloat {
        get {
            requestedConstrainingWidth
        }
        set {
            requestedConstrainingWidth = newValue
        }
    }
    private var requestedConstrainingWidth: CGFloat = 0
    /// Width the current fragments were typeset at. Nil until the first prepare.
    private var lastDisplayWidth: CGFloat?
    var lineWidth: CGFloat {
        ceil(typesetter.maximumLineWidth)
    }
    /// Text, colours, and the typeset line are still the ones on screen. A viewport layout can
    /// leave this line's Metal glyphs where they are.
    /// A pending highlight does not make the glyphs stale: the highlight callback re-typesets when
    /// it lands. Layout can skip the line until then.
    var isPaintStable: Bool {
        !isStringInvalid
            && !isDefaultAttributesInvalid
            && !isTypesetterInvalid
            && !isLineFragmentCacheInvalid
            && _lineHeight != nil
    }

    /// `line.yPosition` when the layout pass last upserted this line's fragments. A line whose Y
    /// moved (Return or a fold above it) must be re-upserted even if its own height did not change.
    var lastLaidOutYPosition: CGFloat?

    /// Only complete, ordinary rows can bypass fragment-window selection.
    var stableScrollFragment: LineFragmentController? {
        guard isPaintStable, isFinishedTypesetting, !isSyntaxHighlightPending,
              line.data.totalLength <= Self.longLineThreshold,
              inlayHints.isEmpty, topInset == 0, numberOfLineFragments == 1,
              lineFragmentControllers.count == 1,
              let controller = lineFragmentControllers.values.first,
              controller.lineFragment === typesetter.lineFragments.first,
              controller.foldPlaceholderText == nil, controller.inlayHints.isEmpty,
              controller.markedRange == nil, controller.highlightedRangeFragments.isEmpty,
              controller.unfocusedAlpha == 1 else { return nil }
        return controller
    }

    var lineFragmentIDs: [LineFragmentID] {
        lineFragmentControllers.values.map { $0.lineFragment.id }
    }

    /// Height of the fragments typeset so far, without the estimate for the rest of the line.
    private var typesetFragmentsHeight: CGFloat {
        typesetter.lineFragments.reduce(0) { $0 + $1.scaledSize.height }
    }

    var lineHeight: CGFloat {
        if let lineHeight = _lineHeight {
            return lineHeight
        } else if typesetter.lineFragments.isEmpty {
            let lineHeight = topInset + estimatedLineFragmentHeight * lineFragmentHeightMultiplier + bottomInset
            _lineHeight = lineHeight
            return lineHeight
        } else {
            // `yOrigin` is the estimated height above a window that does not start at the first
            // character. The typeset fragments cover the window, and the guess covers the tail.
            let knownLineFragmentHeight = typesetter.lineFragments.reduce(0) { $0 + $1.scaledSize.height }
            let remainingNumberOfLineFragments = typesetter.bestGuessNumberOfLineFragments - typesetter.lineFragments.count
            let lineFragmentHeight = estimatedLineFragmentHeight * lineFragmentHeightMultiplier
            let remainingLineFragmentHeight = CGFloat(max(remainingNumberOfLineFragments, 0)) * lineFragmentHeight
            let lineHeight = typesetter.yOrigin + knownLineFragmentHeight + remainingLineFragmentHeight + bottomInset
            _lineHeight = lineHeight
            return lineHeight
        }
    }
    /// Room below the fragments, for an inline completion's extra lines drawn there. Only
    /// one row ever has it (the caret's), and clearing it restores the layout.
    var bottomInset: CGFloat = 0 {
        didSet {
            if bottomInset != oldValue {
                _lineHeight = nil
            }
        }
    }
    /// Room above the first line fragment, for a code vision lens drawn there. The line is that much
    /// taller and its fragments (caret, selection, hit tests) start below it.
    var topInset: CGFloat = 0 {
        didSet {
            if topInset != oldValue {
                typesetter.topInset = topInset
                isTypesetterInvalid = true
                _lineHeight = nil
            }
        }
    }
    var kern: CGFloat = 0 {
        didSet {
            if kern != oldValue {
                isDefaultAttributesInvalid = true
            }
        }
    }
    /// Inlay hints of this line. Each reserves room after the character before it (extra kern),
    /// so the hint can be drawn there without touching the text. Changing them re-typesets the line.
    var inlayHints: [LineInlayHint] = [] {
        didSet {
            if inlayHints.count != oldValue.count || !zip(inlayHints, oldValue).allSatisfy({ $0.hasSameLayout(as: $1) }) {
                isTypesetterInvalid = true
                _lineHeight = nil
            }
        }
    }
    /// Characters whose kern was widened for a hint the last time this line was typeset, so the
    /// widening can be taken back when the hint goes.
    private var hintKernedRanges: [NSRange] = []
    var lineBreakMode: LineBreakMode {
        get {
            typesetter.lineBreakMode
        }
        set {
            typesetter.lineBreakMode = newValue
        }
    }
    var numberOfLineFragments: Int {
        typesetter.lineFragments.count
    }
    var isFinishedTypesetting: Bool {
        typesetter.isFinishedTypesetting
    }
    private(set) var attributedString: NSMutableAttributedString?
    /// `attributedString` has only the theme defaults: nothing has highlighted it since they were applied.
    private var attributesAreDefaults = false

    private let stringView: StringView
    private let invisibleCharacterConfiguration: InvisibleCharacterConfiguration
    private let highlightService: HighlightService
    private let typesetter: LineTypesetter
    private var cachedSyntaxHighlighter: LineSyntaxHighlighter?
    private var lineFragmentControllers: [LineFragmentID: LineFragmentController] = [:]
    private var isLineFragmentCacheInvalid = true
    /// Line-local range currently held in `attributedString`. The whole line when it is short.
    private var typesetWindow = NSRange(location: 0, length: 0)
    func displayedForegroundColor(at lineOffset: Int) -> NSColor? {
        let offset = lineOffset - typesetWindow.location
        guard let attributedString, offset >= 0, offset < attributedString.length else { return nil }
        return attributedString.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor
    }

    func displayedFont(at lineOffset: Int) -> NSFont? {
        let offset = lineOffset - typesetWindow.location
        guard let attributedString, offset >= 0, offset < attributedString.length else { return nil }
        return attributedString.attribute(.font, at: offset, effectiveRange: nil) as? NSFont
    }

    private var measuredCharsPerFragment = 0
    private var measuredFragmentHeight: CGFloat = 0
    /// `typesetter.constrainingWidth` the measurement belongs to. A resize invalidates it.
    private var measuredAtWidth: CGFloat = 0
    private var isStringInvalid = true
    private var isDefaultAttributesInvalid = true
    private var isSyntaxHighlightingInvalid = true
    private var isTypesetterInvalid = true
    private(set) var colorsStale = false
    private var _lineHeight: CGFloat?
    private var lineFragmentTree: LineFragmentTree
    private var syntaxHighlighter: LineSyntaxHighlighter? {
        if let cachedSyntaxHighlighter = cachedSyntaxHighlighter {
            return cachedSyntaxHighlighter
        } else if let syntaxHighlighter = delegate?.lineSyntaxHighlighter(for: self) {
            syntaxHighlighter.theme = theme
            cachedSyntaxHighlighter = syntaxHighlighter
            return syntaxHighlighter
        } else {
            return nil
        }
    }

    init(line: DocumentLineNode,
         stringView: StringView,
         invisibleCharacterConfiguration: InvisibleCharacterConfiguration,
         highlightService: HighlightService) {
        self.line = line
        self.stringView = stringView
        self.invisibleCharacterConfiguration = invisibleCharacterConfiguration
        self.highlightService = highlightService
        self.typesetter = LineTypesetter(lineID: line.id.rawValue)
        let rootLineFragmentNodeData = LineFragmentNodeData(lineFragment: nil)
        self.lineFragmentTree = LineFragmentTree(minimumValue: 0, rootValue: 0, rootData: rootLineFragmentNodeData)
    }

    func prepareToDisplayString(in rect: CGRect, syntaxHighlightAsynchronously: Bool) {
        prepareToDisplayString(.inRect(rect), syntaxHighlightAsynchronously: syntaxHighlightAsynchronously)
    }

    func prepareToDisplayString(toLocation location: Int, syntaxHighlightAsynchronously: Bool) {
        prepareToDisplayString(.toLocation(location), syntaxHighlightAsynchronously: syntaxHighlightAsynchronously)
    }

    func cancelSyntaxHighlighting() {
        syntaxHighlighter?.cancel()
    }

    /// The currently typeset `CTLine`s were built before syntax highlighting completed, so their
    /// colors are `theme.textColor`. Metal must not bake these over already-highlighted glyphs —
    /// see `MetalRenderer.upsertFragment`'s hold-previous-glyphs policy.
    var isSyntaxHighlightPending: Bool {
        isSyntaxHighlightingInvalid && (syntaxHighlighter?.canEventuallyHighlight ?? false)
    }

    func invalidateEverything() {
        isLineFragmentCacheInvalid = true
        isStringInvalid = true
        isTypesetterInvalid = true
        isDefaultAttributesInvalid = true
        isSyntaxHighlightingInvalid = true
        colorsStale = false
        _lineHeight = nil
    }

    /// An edit strictly after the typeset window does not change the characters on screen.
    /// Returns true when the visible fragments can stay; the tail's estimated height still updates.
    /// An edit at the window's edge, or one that grew a fully typeset line, returns false.
    func noteEditAfterTypesetWindow(atLineLocalLocation location: Int) -> Bool {
        guard !isStringInvalid,
              typesetWindow.length > 0,
              location > typesetWindow.upperBound,
              line.data.totalLength > Self.longLineThreshold else {
            return false
        }
        typesetter.virtualLength = line.data.totalLength
        _lineHeight = nil
        return true
    }

    /// False when a long line's typeset window does not cover `rect` (line-local). Short lines are
    /// typeset in full, so scrolling them never needs another window.
    func typesetWindowCovers(_ rect: CGRect) -> Bool {
        guard line.data.totalLength > Self.longLineThreshold else { return true }
        guard typesetWindow.length > 0, !isStringInvalid else { return false }
        let needed = neededRange(for: .inRect(rect), lineLength: line.data.totalLength)
        return typesetWindow.location <= needed.location
            && typesetWindow.upperBound >= min(needed.upperBound, line.data.totalLength)
    }

    /// Starts a highlight that is still pending, without typesetting. A no-op while one is in flight
    /// or the tree is not ready yet.
    func retryPendingSyntaxHighlight() {
        updateSyntaxHighlightingIfNecessary(async: true)
    }

    /// False when a long line's fragments were typeset for a different viewport width.
    func isDisplayWidthCurrent(viewportWidth: CGFloat) -> Bool {
        guard line.data.totalLength > Self.longLineThreshold else { return true }
        guard let lastDisplayWidth else { return false }
        return abs(lastDisplayWidth - displayWidth(viewportWidth: viewportWidth)) < 0.5
    }

    /// `applyColorShift` range length meaning "to the end of the line".
    static let toEnd = Int.max

    /// Shifts cached syntax colors for an in-place edit without re-querying tree-sitter.
    ///
    /// A range of length `toEnd` replaces everything from its location to the end of the line: a
    /// join takes the next line's text in over the delimiter, and the head of the line keeps its
    /// attributes.
    ///
    /// `adoptedAttributes` are the attributes of `text` when it is a line that moved here whole
    /// (a line removed at its start takes the next line's place): they are used instead of the
    /// defaults. `predictsATXHeadings` lets an edit near the start of the line turn it into a
    /// heading (or not) without waiting for the parse.
    @discardableResult
    func applyColorShift(replacing requestedRange: NSRange,
                         with text: String,
                         adopting adoptedAttributes: NSAttributedString? = nil,
                         predictsATXHeadings: Bool = false) -> Bool {
        guard let attributedString,
              !isStringInvalid,
              requestedRange.location >= 0 else {
            return false
        }
        // The range is line-local. A very long line keeps only a window of that line in
        // `attributedString`; translate into the window, and rebuild when the edit falls outside it.
        let origin = typesetWindow.location
        var rangeInString = requestedRange
        if requestedRange.length == Self.toEnd {
            // The tail is the rest of the line. A window that does not start at the first
            // character, or that does not hold the caret, cannot represent it.
            guard origin == 0, requestedRange.location <= attributedString.length else { return false }
            rangeInString.length = attributedString.length - requestedRange.location
        } else if origin > 0 {
            guard requestedRange.location >= origin else { return false }
            rangeInString.location = requestedRange.location - origin
        }
        guard rangeInString.location >= 0,
              rangeInString.length >= 0,
              rangeInString.upperBound <= attributedString.length else {
            return false
        }
        let expectedLength = attributedString.length + (text as NSString).length - rangeInString.length
        let coversWholeLine = origin == 0 && expectedLength == line.data.totalLength
        // A string that holds the whole line must come out exactly as long as the line: anything
        // else means the cache is stale, and the line is rebuilt. Only a long line typeset as a
        // window of itself cannot be checked that way; it must still end inside the line.
        let isPartialWindow = line.data.totalLength > Self.longLineThreshold
            && typesetWindow.length > 0
            && !coversWholeLine
            && origin + expectedLength <= line.data.totalLength
        if requestedRange.length == Self.toEnd {
            guard coversWholeLine else { return false }
        } else {
            guard coversWholeLine || isPartialWindow else { return false }
        }
        if let adoptedAttributes, adoptedAttributes.string == text {
            attributedString.replaceCharacters(in: rangeInString, with: adoptedAttributes)
            if typesetWindow.length > 0 {
                typesetWindow.length = expectedLength
            }
            isTypesetterInvalid = true
            colorsStale = true
            return true
        }
        // Text typed into a scaled run (a markdown heading) keeps its size: at the body size the
        // line shrinks on every keystroke and grows back when the highlight lands, which moves the
        // caret and every line below it.
        var font = theme.font
        if rangeInString.location > 0,
           let neighbour = attributedString.attribute(.font, at: rangeInString.location - 1, effectiveRange: nil) as? NSFont,
           neighbour.pointSize != font.pointSize {
            font = neighbour
        }
        let defaultAttributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: theme.textColor,
            .font: font,
            .kern: kern as NSNumber
        ]
        let wasHeading = origin == 0 && headingLevel(ofFontAt: 0, in: attributedString) != nil
        attributedString.replaceCharacters(in: rangeInString, with: text)
        let insertedRange = NSRange(location: rangeInString.location, length: (text as NSString).length)
        if insertedRange.length > 0 {
            attributedString.addAttributes(defaultAttributes, range: insertedRange)
        }
        if typesetWindow.length > 0 {
            typesetWindow.length = expectedLength
        }
        if wasHeading {
            applyPredictedHeadingFont(to: attributedString)
        } else if origin == 0,
                  predictsATXHeadings,
                  let level = Self.headingLevel(ofMarkerIn: attributedString.string as NSString),
                  requestedRange.location <= level {
            // The edit touched the `#`s or the space after them: this line may have just become a
            // title (a `# ` typed in front of text, or a title copied or moved here). An edit past
            // the marker never gets here, so typing in a `# comment` inside a code fence does not
            // change size on every keystroke.
            applyNewHeadingStyle(level: level, to: attributedString)
        }
        isTypesetterInvalid = true
        colorsStale = true
        return true
    }

    /// The attributes this line shows for its current text, for a line that is about to take its
    /// place. `nil` when they do not describe the text on screen or carry inlay hint widening.
    var attributesForMovedLine: NSAttributedString? {
        guard let attributedString, !isStringInvalid, hintKernedRanges.isEmpty else {
            return nil
        }
        return NSAttributedString(attributedString: attributedString)
    }

    /// Takes the attributes of the line that used to hold this line's text, for a new line created
    /// by an insert at the start of that line. Returns `false` unless `source` is exactly this
    /// line's text, so a wrong guess about which line moved cannot show wrong text.
    @discardableResult
    func adoptAttributes(from source: NSAttributedString) -> Bool {
        guard isStringInvalid,
              source.length == line.data.totalLength,
              stringView.substring(in: NSRange(location: line.location, length: line.data.totalLength)) == source.string else {
            return false
        }
        attributedString = NSMutableAttributedString(attributedString: source)
        typesetWindow = NSRange(location: 0, length: source.length)
        hintKernedRanges = []
        isStringInvalid = false
        isDefaultAttributesInvalid = false
        isSyntaxHighlightingInvalid = false
        isTypesetterInvalid = true
        attributesAreDefaults = false
        // The colors are the old line's: the parse that follows the edit replaces them.
        colorsStale = true
        return true
    }

    private static let headingHighlightNames = (1...6).map { "markup.heading.\($0)" }

    /// The heading level (1...6) whose theme font is the font at `index`, or `nil`.
    private func headingLevel(ofFontAt index: Int, in attributedString: NSAttributedString) -> Int? {
        guard index < attributedString.length,
              let font = attributedString.attribute(.font, at: index, effectiveRange: nil) as? NSFont,
              font.pointSize != theme.font.pointSize else {
            return nil
        }
        for (offset, name) in Self.headingHighlightNames.enumerated() {
            if let headingFont = theme.font(for: name), headingFont.pointSize == font.pointSize {
                return offset + 1
            }
        }
        return nil
    }

    /// Editing the `#`s of a line that is a heading changes its level, and with it the font size.
    /// Without this the line keeps the old size until the parse lands, then jumps. The parse stays
    /// authoritative: a wrong guess is replaced by its result like any other shifted color.
    private func applyPredictedHeadingFont(to attributedString: NSMutableAttributedString) {
        let string = attributedString.string as NSString
        let level = Self.headingLevel(ofMarkerIn: string)
        let font = level.flatMap { theme.font(for: Self.headingHighlightNames[$0 - 1]) } ?? theme.font
        attributedString.addAttribute(.font, value: font, range: NSRange(location: 0, length: string.length))
    }

    /// A line that was not a heading starts like one: give it the heading font and color the parse
    /// is expected to. The parse stays authoritative.
    private func applyNewHeadingStyle(level: Int, to attributedString: NSMutableAttributedString) {
        let name = Self.headingHighlightNames[level - 1]
        let range = NSRange(location: 0, length: attributedString.length)
        if let font = theme.font(for: name) {
            attributedString.addAttribute(.font, value: font, range: range)
        }
        if let color = theme.textColor(for: name) {
            attributedString.addAttribute(.foregroundColor, value: color, range: range)
        }
    }

    /// The level (1...6) of the ATX heading marker a line starts with: one to six `#`s followed by
    /// a space, a tab or the end of the line.
    private static func headingLevel(ofMarkerIn string: NSString) -> Int? {
        var hashes = 0
        while hashes < string.length, string.character(at: hashes) == 0x23 /* # */ {
            hashes += 1
        }
        let isMarker = hashes >= 1 && hashes <= 6
            && (hashes == string.length || [0x20, 0x09, 0x0A, 0x0D].contains(string.character(at: hashes)))
        return isMarker ? hashes : nil
    }

    func markColorsStale() {
        colorsStale = true
        isTypesetterInvalid = true
    }

    func invalidateSyntaxHighlighter() {
        cachedSyntaxHighlighter = nil
    }

    func invalidateSyntaxHighlighting() {
        isTypesetterInvalid = true
        isDefaultAttributesInvalid = true
        isSyntaxHighlightingInvalid = true
        _lineHeight = nil
    }

    /// The line's text and typeset glyphs are still valid. The next highlight pass only
    /// replaces colours, so Metal does not re-extract the line until that pass finishes.
    func invalidateSyntaxColorsOnly() {
        isSyntaxHighlightingInvalid = true
    }

    /// A batch edit left this line's text alone, though it may have moved. Keeps the typeset line
    /// and its colors on screen until the parse that follows recolors them in place. Returns
    /// `false` when the cached text no longer fits the line, and the controller must be dropped.
    func keepAfterBatchEdit() -> Bool {
        guard let attributedString,
              !isStringInvalid,
              attributedString.length == line.data.totalLength else {
            return false
        }
        // A pass started against the old tree must not mark the line highlighted.
        cancelSyntaxHighlighting()
        if syntaxHighlighter?.canEventuallyHighlight ?? false {
            isSyntaxHighlightingInvalid = true
        }
        return true
    }

    /// Pass `lineYPosition` when the caller already has it; reading `line.yPosition` walks the line index.
    func lineFragmentControllers(in rect: CGRect, lineYPosition: CGFloat? = nil) -> [LineFragmentController] {
        let lineYPosition = lineYPosition ?? line.yPosition
        let localMinY = rect.minY - lineYPosition
        let localMaxY = rect.maxY - lineYPosition
        let query = LineFragmentFrameQuery(range: localMinY ... localMaxY)
        return lineFragmentControllers(matching: query)
    }

    func lineFragmentNode(containingCharacterAt location: Int) -> LineFragmentNode? {
        let total = lineFragmentTree.nodeTotalValue
        guard total >= 0 else {
            return nil
        }
        let clamped = min(max(location, 0), total)
        return lineFragmentTree.node(containingLocation: clamped)
    }

    func lineFragmentNode(atIndex index: Int) -> LineFragmentNode {
        lineFragmentTree.node(atIndex: index)
    }

    func setMarkedTextOnLineFragments(_ range: NSRange?) {
        for (_, lineFragmentController) in lineFragmentControllers {
            let lineFragment = lineFragmentController.lineFragment
            if let range = range, range.overlaps(lineFragment.visibleRange) {
                lineFragmentController.markedRange = range
            } else {
                lineFragmentController.markedRange = nil
            }
        }
    }
}

private extension LineController {
    private func prepareToDisplayString(_ typesetAmount: TypesetAmount, syntaxHighlightAsynchronously: Bool) {
        applyDisplayWidth(for: typesetAmount)
        prepareString(for: typesetAmount, syntaxHighlightAsynchronously: syntaxHighlightAsynchronously)
        typesetLineFragments(typesetAmount)
        if line.data.totalLength > Self.longLineThreshold, let fragment = typesetter.lineFragments.first {
            measuredCharsPerFragment = max(fragment.visibleRange.length, 1)
            measuredFragmentHeight = max(fragment.scaledSize.height, 1)
            measuredAtWidth = typesetter.constrainingWidth
        }
    }

    /// Long lines break at the viewport width. Shorter lines keep the width LayoutManager assigned,
    /// including the 10,000 pt cap used when wrapping is off.
    private func applyDisplayWidth(for amount: TypesetAmount) {
        let lineIsLong = line.data.totalLength > Self.longLineThreshold
        let width: CGFloat
        if lineIsLong {
            switch amount {
            case .inRect(let rect):
                width = displayWidth(viewportWidth: rect.width)
            case .toLocation:
                width = lastDisplayWidth ?? min(max(requestedConstrainingWidth, 1), 1_200)
            }
        } else {
            width = requestedConstrainingWidth
        }
        if lineIsLong {
            lastDisplayWidth = width
        }
        guard abs(typesetter.constrainingWidth - width) > 0.5 else { return }
        typesetter.constrainingWidth = width
        isTypesetterInvalid = true
        _lineHeight = nil
        guard lineIsLong else { return }
        measuredCharsPerFragment = 0
        measuredFragmentHeight = 0
        measuredAtWidth = 0
        isStringInvalid = true
        isLineFragmentCacheInvalid = true
    }

    private func displayWidth(viewportWidth: CGFloat) -> CGFloat {
        min(max(requestedConstrainingWidth, 1), max(viewportWidth, 1))
    }

    private func prepareString(for typesetAmount: TypesetAmount, syntaxHighlightAsynchronously: Bool) {
        // Cancel only when the line's string or default attributes are about to be rebuilt.
        // Cancelling on every layout pass restarts in-flight work and starves highlighting
        // while the viewport is laid out at display refresh.
        if isStringInvalid || isDefaultAttributesInvalid {
            syntaxHighlighter?.cancel()
        }
        clearLineFragmentControllersIfNecessary()
        updateStringIfNecessary(for: typesetAmount)
        updateDefaultAttributesIfNecessary()
        updateSyntaxHighlightingIfNecessary(async: syntaxHighlightAsynchronously)
        updateTypesetterIfNecessary()
    }

    private func typesetLineFragments(_ typesetAmount: TypesetAmount) {
        let newLineFragments: [LineFragment]
        switch typesetAmount {
        case .inRect(let rect):
            newLineFragments = typesetter.typesetLineFragments(in: rect)
        case .toLocation(let location):
            // When typesetting to a location we'll typeset an additional line fragment to ensure that we can display the text surrounding that location.
            newLineFragments = typesetter.typesetLineFragments(toLocation: location, additionalLineFragmentCount: 1)
        }
        updateLineHeight(for: newLineFragments)
    }

    private func clearLineFragmentControllersIfNecessary() {
        if isLineFragmentCacheInvalid {
            lineFragmentControllers.removeAll(keepingCapacity: true)
            isLineFragmentCacheInvalid = false
        }
    }

    private func updateStringIfNecessary(for amount: TypesetAmount) {
        let lineLength = line.data.totalLength
        let window = lineLength > Self.longLineThreshold
            ? windowRange(for: amount, lineLength: lineLength)
            : NSRange(location: 0, length: lineLength)
        guard isStringInvalid || window != typesetWindow else { return }
        let range = NSRange(location: line.location + window.location, length: window.length)
        if let string = stringView.substring(in: range) {
            attributedString = NSMutableAttributedString(string: string)
        } else {
            attributedString = nil
        }
        typesetWindow = window
        hintKernedRanges = []
        isStringInvalid = false
        isDefaultAttributesInvalid = true
        isSyntaxHighlightingInvalid = true
        isTypesetterInvalid = true
    }

    /// The line-local slice to copy. An existing window that already covers the request is kept.
    private func windowRange(for amount: TypesetAmount, lineLength: Int) -> NSRange {
        let needed = neededRange(for: amount, lineLength: lineLength)
        if typesetWindow.length > 0,
           measuredCharsPerFragment > 0,
           abs(measuredAtWidth - typesetter.constrainingWidth) < 0.5,
           typesetWindow.location <= needed.location,
           typesetWindow.upperBound >= min(needed.upperBound, lineLength) {
            return typesetWindow
        }
        let chars = max(charsPerFragment(), 1)
        let start = min((needed.location / chars) * chars, max(lineLength - 1, 0))
        let end = min(lineLength, max(needed.upperBound + chars, start + chars))
        let cappedEnd = min(end, start + Self.longLineWindowCap)
        return NSRange(location: start, length: max(cappedEnd - start, 0))
    }

    private func neededRange(for amount: TypesetAmount, lineLength: Int) -> NSRange {
        switch amount {
        case .toLocation(let location):
            // `typesetLineController` asks for the whole line. On a long line that would copy it.
            // A few rows around the location are enough for the caret; the viewport pass replaces
            // this when it has a rect.
            let chars = max(charsPerFragment(), 1)
            if location >= lineLength {
                if typesetWindow.length > 0, measuredCharsPerFragment > 0 { return typesetWindow }
                return NSRange(location: 0, length: min(chars * 8, lineLength))
            }
            let loc = min(max(location, 0), max(lineLength - 1, 0))
            let span = chars * 8
            let start = max(0, loc - span / 2)
            return NSRange(location: start, length: min(span, lineLength - start))
        case .inRect(let rect):
            let chars = charsPerFragment()
            let height = max(measuredFragmentHeight, estimatedLineFragmentHeight * lineFragmentHeightMultiplier)
            let safeHeight = max(height, 1)
            let first = max(0, Int(rect.minY / safeHeight) * chars)
            let rows = max(Int(ceil(max(rect.height, safeHeight) / safeHeight)) + 2, 1)
            let length = min(max(lineLength - min(first, lineLength), 0), chars * rows)
            let start = min(first, max(lineLength - length, 0))
            return NSRange(location: start, length: min(length, max(lineLength - start, 0)))
        }
    }

    private func charsPerFragment() -> Int {
        if measuredCharsPerFragment > 0, abs(measuredAtWidth - typesetter.constrainingWidth) < 0.5 {
            return measuredCharsPerFragment
        }
        return seedCharsPerFragment()
    }

    private func seedCharsPerFragment() -> Int {
        let charWidth = max(("n" as NSString).size(withAttributes: [.font: theme.font]).width, 1)
        return max(Int(max(typesetter.constrainingWidth, 1) / charWidth), 1)
    }

    private func yOrigin(for index: Int) -> CGFloat {
        guard index > 0 else { return typesetter.topInset }
        let chars = max(charsPerFragment(), 1)
        let height = max(measuredFragmentHeight, estimatedLineFragmentHeight * lineFragmentHeightMultiplier)
        return typesetter.topInset + CGFloat(index / chars) * height
    }

    private func updateDefaultAttributesIfNecessary() {
        if isDefaultAttributesInvalid {
            if let input = createLineSyntaxHighlightInput() {
                let defaultStringAttributes = DefaultStringAttributes(
                    textColor: theme.textColor,
                    font: theme.font,
                    kern: kern,
                    tabWidth: tabWidth
                )
                defaultStringAttributes.apply(to: input.attributedString)
                attributesAreDefaults = true
            }
            isDefaultAttributesInvalid = false
            isSyntaxHighlightingInvalid = true
            isTypesetterInvalid = true
        }
    }

    private func updateTypesetterIfNecessary() {
        if isTypesetterInvalid {
            lineFragmentTree.reset(rootValue: 0, rootData: LineFragmentNodeData(lineFragment: nil))
            typesetter.indexOrigin = typesetWindow.location
            typesetter.virtualLength = line.data.totalLength
            typesetter.yOrigin = yOrigin(for: typesetWindow.location)
            typesetter.reset()
            if let attributedString {
                applyInlayHintKern(to: attributedString)
                typesetter.prepareToTypeset(attributedString)
            }
            isTypesetterInvalid = false
        }
    }

    /// Adds each hint's width to the kern of the character before it, after taking back the widening
    /// of hints that are gone. Setting (not adding) keeps a re-typeset from widening twice.
    private func applyInlayHintKern(to attributedString: NSMutableAttributedString) {
        // A chip at the first character has no character before it to widen; the first fragment
        // keeps room for it in front of the text.
        typesetter.firstLineLeadingInset = LineInlayHint.leadingInset(of: inlayHints)
        for range in hintKernedRanges where range.upperBound <= attributedString.length {
            attributedString.addAttribute(.kern, value: kern, range: range)
        }
        hintKernedRanges = []
        var previousOffset: Int?
        for hint in inlayHints {
            let local = hint.localOffset - typesetWindow.location
            guard local >= 1, local <= attributedString.length else { continue }
            guard local != previousOffset else { continue }
            previousOffset = local
            let range = NSRange(location: local - 1, length: 1)
            attributedString.addAttribute(.kern, value: kern + hint.width + hint.followingWidth, range: range)
            hintKernedRanges.append(range)
        }
    }

    private func updateSyntaxHighlightingIfNecessary(async: Bool) {
        // A color-shifted keystroke must not query tree-sitter while the tree is still
        // catching up. Once a parse has explicitly invalidated colours, highlight anyway.
        if colorsStale, !async, !isSyntaxHighlightingInvalid {
            return
        }
        guard isSyntaxHighlightingInvalid else {
            return
        }
        guard let syntaxHighlighter = syntaxHighlighter else {
            return
        }
        guard syntaxHighlighter.canHighlight else {
            // Leave `isSyntaxHighlightingInvalid` true so the next layout retries once the tree exists.
            return
        }
        guard let input = createLineSyntaxHighlightInput() else {
            isSyntaxHighlightingInvalid = false
            return
        }
        let forceAsync = input.byteRange.length.utf16Length > TreeSitterPerformanceConstants.maxSyncQueryLength
        if async || forceAsync {
            if syntaxHighlighter.syntaxHighlightFromCache(input) {
                // An older async pass for this line re-checks cancellation on main before applying.
                syntaxHighlighter.cancel()
                colorsStale = false
                isSyntaxHighlightingInvalid = false
                isTypesetterInvalid = true
                return
            }
            if syntaxHighlighter.isHighlighting {
                return
            }
            syntaxHighlighter.syntaxHighlight(input) { [weak self] result in
                // Highlighters deliver on the main queue. A `Task` hop here queued every visible
                // line's completion behind the next runloop turn (~100 ms under a scroll).
                MainActor.assumeIsolated {
                    if case .failure(let error as TreeSitterSyntaxHighlighterError) = result,
                       error == .syntaxTreeNotReady || error == .textChanged, let self {
                        // The parse that made the tree unavailable may already have run its
                        // layout, which skipped this line while the query was in flight. A result
                        // dropped because the text moved needs the same retry.
                        if self.syntaxHighlighter?.canHighlight == true {
                            self.delegate?.lineControllerDidInvalidateLineWidthDuringAsyncSyntaxHighlight(self)
                        }
                        return
                    }
                    if case .success = result, let self = self {
                        let oldWidth = self.lineWidth
                        let oldTypesetHeight = self.typesetFragmentsHeight
                        self.colorsStale = false
                        self.isSyntaxHighlightingInvalid = false
                        let colorsChanged = (self.syntaxHighlighter as? TreeSitterSyntaxHighlighter)?.lastHighlightChangedAttributes ?? true
                        guard colorsChanged else {
                            // The CTLine is still right, but Metal may hold this line's glyphs
                            // from a pending-highlight extract (index-shifted colour samples).
                            // Re-upsert so it re-extracts as highlighted; unchanged fragments no-op.
                            self.delegate?.lineControllerDidRefreshDisplayedLineFragments(self)
                            return
                        }
                        self.isTypesetterInvalid = true
                        self.redisplayLineFragments()
                        self.delegate?.lineControllerDidRefreshDisplayedLineFragments(self)
                        // A capture with its own font (a markdown heading) changes the height too.
                        // Compare typeset fragments only: `lineHeight` also estimates the rest of
                        // the line, and that estimate moving is not a reason to relayout.
                        if abs(self.lineWidth - oldWidth) > CGFloat.ulpOfOne
                            || abs(self.typesetFragmentsHeight - oldTypesetHeight) > CGFloat.ulpOfOne {
                            self.delegate?.lineControllerDidInvalidateLineWidthDuringAsyncSyntaxHighlight(self)
                        }
                    }
                }
            }
        } else {
            syntaxHighlighter.cancel()
            syntaxHighlighter.syntaxHighlight(input)
            guard syntaxHighlighter.lastSyncHighlightWasComplete else {
                // Stay pending; the next layout (or the parse's recolour) retries.
                return
            }
            colorsStale = false
            isSyntaxHighlightingInvalid = false
            isTypesetterInvalid = true
        }
    }

    private func updateLineHeight(for lineFragments: [LineFragment]) {
        var previousNode: LineFragmentNode?
        for lineFragment in lineFragments {
            let length = lineFragment.range.length
            let data = LineFragmentNodeData(lineFragment: lineFragment)
            if lineFragment.index < lineFragmentTree.nodeTotalCount {
                let node = lineFragmentTree.node(atIndex: lineFragment.index)
                let heightDifference = abs(lineFragment.baseSize.height - node.data.lineFragmentHeight)
                if heightDifference > CGFloat.ulpOfOne {
                    _lineHeight = nil
                }
                node.value = length
                node.data.lineFragment = lineFragment
                node.updateTotalLineFragmentHeight()
                lineFragmentTree.updateAfterChangingChildren(of: node)
                previousNode = node
            } else if let thisPreviousNode = previousNode {
                let newNode = lineFragmentTree.insertNode(value: length, data: data, after: thisPreviousNode)
                newNode.updateTotalLineFragmentHeight()
                previousNode = newNode
                _lineHeight = nil
            } else {
                let thisPreviousNode = lineFragmentTree.node(atIndex: lineFragment.index - 1)
                let newNode = lineFragmentTree.insertNode(value: length, data: data, after: thisPreviousNode)
                newNode.updateTotalLineFragmentHeight()
                previousNode = newNode
                _lineHeight = nil
            }
        }
    }

    private func createLineSyntaxHighlightInput() -> LineSyntaxHighlighterInput? {
        if let attributedString = attributedString {
            let byteRange: ByteRange
            if typesetWindow.location == 0, typesetWindow.length == line.data.totalLength {
                byteRange = line.data.totalByteRange
            } else {
                let absolute = NSRange(location: line.location + typesetWindow.location, length: attributedString.length)
                byteRange = ByteRange(utf16Range: absolute)
            }
            // Only the first pass after the defaults were applied may skip the reset; assume every
            // input handed out gets highlighted.
            let hasOnlyDefaultAttributes = attributesAreDefaults
            attributesAreDefaults = false
            return LineSyntaxHighlighterInput(
                attributedString: attributedString,
                byteRange: byteRange,
                hasOnlyDefaultAttributes: hasOnlyDefaultAttributes
            )
        } else {
            return nil
        }
    }

    private func lineFragmentController(for lineFragment: LineFragment) -> LineFragmentController {
        if let lineFragmentController = lineFragmentControllers[lineFragment.id] {
            lineFragmentController.lineFragment = lineFragment
            return lineFragmentController
        } else {
            let lineFragmentController = LineFragmentController(lineFragment: lineFragment)
            lineFragmentControllers[lineFragment.id] = lineFragmentController
            applyTheme(to: lineFragmentController)
            return lineFragmentController
        }
    }

    private func redisplayLineFragments() {
        let typesetLength = typesetter.typesetLength
        _lineHeight = nil
        updateTypesetterIfNecessary()
        let newLineFragments = typesetter.typesetLineFragments(toLocation: typesetLength)
        updateLineHeight(for: newLineFragments)
        reapplyLineFragmentToLineFragmentControllers()
    }

    private func reapplyLineFragmentToLineFragmentControllers() {
        for (_, lineFragmentController) in lineFragmentControllers {
            let lineFragmentID = lineFragmentController.lineFragment.id
            if let lineFragment = typesetter.lineFragment(withID: lineFragmentID) {
                lineFragmentController.lineFragment = lineFragment
            }
        }
    }

    private func lineFragmentControllers<T: RedBlackTreeSearchQuery>(matching query: T)
    -> [LineFragmentController] where T.NodeID == LineFragmentNodeID, T.NodeValue == Int, T.NodeData == LineFragmentNodeData {
        let queryResult = lineFragmentTree.search(using: query)
        return queryResult.compactMap { match in
            if let lineFragment = match.node.data.lineFragment {
                return lineFragmentController(for: lineFragment)
            } else {
                return nil
            }
        }
    }

    private func applyThemeToAllLineFragmentControllers() {
        for (_, lineFragmentController) in lineFragmentControllers {
            applyTheme(to: lineFragmentController)
        }
    }

    private func applyTheme(to lineFragmentController: LineFragmentController) {
        lineFragmentController.markedTextBackgroundColor = theme.markedTextBackgroundColor
        lineFragmentController.markedTextBackgroundCornerRadius = theme.markedTextBackgroundCornerRadius
    }

    private func lineFragment(closestTo point: CGPoint) -> LineFragment? {
        var closestLineFragment = typesetter.lineFragments.last
        for lineFragment in typesetter.lineFragments {
            let lineMaxY = lineFragment.yPosition + lineFragment.scaledSize.height
            if point.y <= lineMaxY {
                closestLineFragment = lineFragment
                break
            }
        }
        return closestLineFragment
    }
}

// MARK: - Fold placeholder
extension LineController {
    /// The placeholder the line was last painted with, `nil` when it had none.
    var paintedFoldPlaceholder: String? {
        guard let lastFragment = typesetter.lineFragments.last else {
            return nil
        }
        return lineFragmentController(for: lastFragment).foldPlaceholderText
    }

    /// Placeholder chip rect in line-local coordinates (last visual fragment).
    func foldPlaceholderRect() -> CGRect? {
        guard let lastFragment = typesetter.lineFragments.last else {
            return nil
        }
        guard let localRect = lineFragmentController(for: lastFragment).foldPlaceholderRect() else {
            return nil
        }
        return localRect.offsetBy(dx: 0, dy: lastFragment.yPosition)
    }
}

struct LineCaretMetrics {
    var barRect: CGRect
    var advance: CGFloat
    var descent: CGFloat
    var coveredText: String
    var coveredFont: NSFont
}

// MARK: - EditorTextInput
extension LineController {
    func caretRect(atIndex lineLocalLocation: Int, beforeInlayHint: Bool = false) -> CGRect {
        for lineFragment in typesetter.lineFragments {
            if let caretLocation = lineFragment.caretLocation(forLineLocalLocation: lineLocalLocation) {
                let xPosition = caretX(in: lineFragment, atLocalOffset: caretLocation, beforeInlayHint: beforeInlayHint)
                let yPosition = lineFragment.yPosition + (lineFragment.scaledSize.height - lineFragment.baseSize.height) / 2
                return CGRect(x: xPosition, y: yPosition, width: Caret.width, height: lineFragment.baseSize.height)
            }
        }
        let yPosition = (estimatedLineFragmentHeight * lineFragmentHeightMultiplier - estimatedLineFragmentHeight) / 2
        return CGRect(x: 0, y: yPosition, width: Caret.width, height: estimatedLineFragmentHeight)
    }

    /// Bar geometry plus the width and text of the character after the caret. Called only when the
    /// caret is a block or an underline. ``caretRect(atIndex:)`` stays the cheap bar lookup that
    /// selection and hit testing use.
    func caretMetrics(atIndex lineLocalLocation: Int, beforeInlayHint: Bool = false) -> LineCaretMetrics {
        let font = caretFont(at: lineLocalLocation)
        for lineFragment in typesetter.lineFragments {
            guard let caretLocation = lineFragment.caretLocation(forLineLocalLocation: lineLocalLocation) else {
                continue
            }
            let xPosition = caretX(in: lineFragment, atLocalOffset: caretLocation, beforeInlayHint: beforeInlayHint)
            let yPosition = lineFragment.yPosition + (lineFragment.scaledSize.height - lineFragment.baseSize.height) / 2
            let barRect = CGRect(x: xPosition, y: yPosition, width: Caret.width, height: lineFragment.baseSize.height)
            let covered = coveredCharacter(in: lineFragment, caretLocation: caretLocation, font: font)
            return LineCaretMetrics(
                barRect: barRect,
                advance: covered.advance,
                descent: lineFragment.descent,
                coveredText: covered.text,
                coveredFont: font
            )
        }
        let yPosition = (estimatedLineFragmentHeight * lineFragmentHeightMultiplier - estimatedLineFragmentHeight) / 2
        let barRect = CGRect(x: 0, y: yPosition, width: Caret.width, height: estimatedLineFragmentHeight)
        return LineCaretMetrics(
            barRect: barRect,
            advance: spaceAdvance(font),
            descent: font.descender.magnitude,
            coveredText: "",
            coveredFont: font
        )
    }

    private func caretFont(at lineLocalLocation: Int) -> NSFont {
        guard let attributedString, lineLocalLocation >= 0, lineLocalLocation < attributedString.length else {
            return theme.font
        }
        return attributedString.attribute(.font, at: lineLocalLocation, effectiveRange: nil) as? NSFont ?? theme.font
    }

    /// Width of the grapheme after the caret, and the text a block caret redraws. A caret at the
    /// end of the line (or on a newline) is one space wide and covers nothing.
    private func coveredCharacter(in lineFragment: LineFragment, caretLocation: Int, font: NSFont) -> (advance: CGFloat, text: String) {
        let space = spaceAdvance(font)
        let upper = lineFragment.visibleRange.upperBound
        guard caretLocation < upper else {
            return (space, "")
        }
        let absolute = line.location + caretLocation
        guard absolute >= 0, absolute < stringView.length else {
            return (space, "")
        }
        let cluster = stringView.rangeOfComposedCharacterSequence(at: absolute)
        let endLocal = cluster.upperBound - line.location
        guard endLocal > caretLocation, endLocal <= upper else {
            return (space, "")
        }
        let startX = caretX(in: lineFragment, atLocalOffset: caretLocation, beforeInlayHint: false)
        // A hint right after the character widens it (kern); the caret covers the character only.
        let endX = caretX(in: lineFragment, atLocalOffset: endLocal, beforeInlayHint: true)
        let advance = endX - startX
        guard advance >= 1 else {
            return (space, "")
        }
        let text = stringView.substring(in: NSRange(location: absolute, length: endLocal - caretLocation)) ?? ""
        if text.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return (advance, "")
        }
        return (advance, text)
    }

    private func spaceAdvance(_ font: NSFont) -> CGFloat {
        max((" " as NSString).size(withAttributes: [.font: font]).width, 1)
    }

    func firstRect(for lineLocalRange: NSRange) -> CGRect {
        for lineFragment in typesetter.lineFragments {
            if let caretRange = lineFragment.caretRange(forLineLocalRange: lineLocalRange) {
                let finalIndex = min(lineFragment.visibleRange.upperBound, caretRange.upperBound)
                let xStart = caretX(in: lineFragment, atLocalOffset: caretRange.location, beforeInlayHint: false)
                // A range that ends at a hint does not include the hint's chip.
                let xEnd = caretX(in: lineFragment, atLocalOffset: finalIndex, beforeInlayHint: true)
                let yPosition = lineFragment.yPosition + (lineFragment.scaledSize.height - lineFragment.baseSize.height) / 2
                return CGRect(x: xStart, y: yPosition, width: max(xEnd - xStart, 0), height: lineFragment.baseSize.height)
            }
        }
        return CGRect(x: 0, y: 0, width: 0, height: estimatedLineFragmentHeight * lineFragmentHeightMultiplier)
    }

    func closestIndex(to point: CGPoint) -> Int {
        guard let closestLineFragment = lineFragment(closestTo: point) else {
            return line.location
        }
        return closestIndex(toX: point.x, in: closestLineFragment)
    }

    /// The document index of the caret position closest to `x` in `closestLineFragment`.
    func closestIndex(toX x: CGFloat, in closestLineFragment: LineFragment) -> Int {
        // The line's first fragment keeps room for a line-start chip; Core Text knows only the text.
        let inset = closestLineFragment.leadingInset
        if inset > 0, x < inset { return line.location }
        let textPoint = CGPoint(x: x - inset, y: 0)
        var localLocation = min(
            CTLineGetStringIndexForPosition(closestLineFragment.line, textPoint) + closestLineFragment.typesetterOrigin,
            line.data.length
        )
        if !inlayHints.isEmpty, let adjusted = inlayAdjustedIndex(forX: textPoint.x, in: closestLineFragment) {
            localLocation = adjusted
        }
        return line.location + localLocation
    }

    /// The width a hint in front of the character at `offset` adds to the character before it, or 0.
    func inlayHintWidth(atLocalOffset offset: Int) -> CGFloat {
        inlayHints.first { $0.localOffset == offset }?.width ?? 0
    }

    /// X of the caret at `offset` in `fragment`. At a hint's offset the caret is behind the chip, or
    /// in front of it with `beforeInlayHint`; elsewhere it is where Core Text puts it.
    func caretX(in fragment: LineFragment, atLocalOffset offset: Int, beforeInlayHint: Bool) -> CGFloat {
        let inset = fragment.leadingInset
        // A line-start chip fills the start of the inset: the caret is in front of it, or behind it and in
        // front of any ghost text, which sits between the chip and the text.
        if inset > 0, offset == 0 { return beforeInlayHint ? 0 : LineInlayHint.leadingChipWidth(of: inlayHints) }
        guard !inlayHints.isEmpty,
              let hint = inlayHints.first(where: { $0.localOffset == offset }),
              offset > fragment.range.location, offset <= fragment.range.upperBound else {
            return fragment.offsetForStringIndex(offset) + inset
        }
        let start = hint.leadingX(in: fragment.line, typesetterOrigin: fragment.typesetterOrigin) + inset
        // The caret always sits in front of ghost text, after any semantic chip.
        if hint.kind == .inlineCompletion { return start }
        return beforeInlayHint ? start : start + hint.width
    }

    /// The chip under `point` (line-local) and the UTF-16 offset in its label the point is over, for a
    /// click on a part of the label. Ghost text has no parts.
    func inlayLabelHit(at point: CGPoint) -> (anchor: Int, labelOffset: Int)? {
        guard let fragment = lineFragment(closestTo: point),
              point.y >= fragment.yPosition, point.y < fragment.yPosition + fragment.scaledSize.height else { return nil }
        for hint in inlayHints where hint.kind != .inlineCompletion && !hint.label.isEmpty {
            let isHere = hint.localOffset == 0
                ? fragment.index == 0
                : hint.localOffset > fragment.range.location && hint.localOffset <= fragment.range.upperBound
            guard isHere else { continue }
            let pillStart = hint.leadingX(in: fragment.line, typesetterOrigin: fragment.typesetterOrigin) + fragment.leadingInset + hint.leadingPadding
            let textStart = pillStart + InlayHintAppearance.horizontalPadding
            let textWidth = hint.appearance.textWidth(of: hint.label)
            guard point.x >= pillStart, point.x < textStart + textWidth + InlayHintAppearance.horizontalPadding else { continue }
            guard let offset = hint.labelOffset(atTextX: point.x - textStart) else { return nil }
            return (line.location + hint.localOffset, offset)
        }
        return nil
    }

    func inlayHintAnchor(at point: CGPoint) -> Int? {
        guard let fragment = lineFragment(closestTo: point),
              point.y >= fragment.yPosition, point.y < fragment.yPosition + fragment.scaledSize.height else { return nil }
        if fragment.leadingInset > 0, point.x >= 0, point.x < LineInlayHint.leadingChipWidth(of: inlayHints) { return line.location }
        for hint in inlayHints where hint.kind != .inlineCompletion
            && hint.localOffset > fragment.range.location && hint.localOffset <= fragment.range.upperBound {
            let start = hint.leadingX(in: fragment.line, typesetterOrigin: fragment.typesetterOrigin) + fragment.leadingInset
            if point.x >= start, point.x < start + hint.width {
                return line.location + hint.localOffset
            }
        }
        return nil
    }

    /// Core Text sees "character plus chip" as one wide glyph and splits it in the middle of the
    /// whole. A click on the chip puts the caret at the hint; one on the character before it splits
    /// at the middle of the character alone.
    private func inlayAdjustedIndex(forX x: CGFloat, in fragment: LineFragment) -> Int? {
        var previousOffset: Int?
        for hint in inlayHints where hint.localOffset > fragment.range.location && hint.localOffset <= fragment.range.upperBound {
            guard hint.localOffset != previousOffset else { continue }
            previousOffset = hint.localOffset
            let chipStart = hint.leadingX(in: fragment.line, typesetterOrigin: fragment.typesetterOrigin)
            let end = chipStart + hint.width + hint.followingWidth
            if x >= chipStart, x < end {
                return hint.localOffset
            }
            guard x < chipStart else { continue }
            let previous = stringView.rangeOfComposedCharacterSequence(at: line.location + hint.localOffset - 1)
            let previousOffset = previous.location - line.location
            let previousStart = fragment.offsetForStringIndex(previousOffset)
            if x >= previousStart {
                return x < (previousStart + chipStart) / 2 ? previousOffset : hint.localOffset
            }
        }
        return nil
    }
}
