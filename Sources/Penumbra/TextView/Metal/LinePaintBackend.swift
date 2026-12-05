import CoreText
import Foundation
@preconcurrency import AppKit

@MainActor
protocol LinePaintBackend: AnyObject {
    var trackedFragmentIDs: Set<LineFragmentID> { get }
    /// LayoutManager supplies the payload; the backend does not read `LineFragmentController`.
    func upsertFragment(_ spec: LineFragmentPaintSpec)
    func removeFragments(ids: Set<LineFragmentID>)
    func invalidateGlyphs(forLineIDs ids: Set<DocumentLineNodeID>)
    func setViewport(_ viewport: CGRect, canvasFrame: CGRect, scale: CGFloat)
    func setCanvasPaintSpec(_ spec: CanvasPaintSpec)
    func setNeedsDisplay()
    func compactInstanceBuffers()
    /// Line insertion/deletion shifts every following fragment. Metal must rebuild from the
    /// updated frames even when the edited line's glyphs did not change.
    func invalidateForLineStructureChange()
    /// Whether these fragments' last upsert is still what this pass would paint: same cull rect,
    /// cache not dropped (scale change, raster budget, glyph invalidation). A layout pass may skip
    /// re-upserting a line only when this is true.
    func isPaintCurrent(for ids: [LineFragmentID]) -> Bool
}

struct CanvasPaintSpec {
    var frame: CGRect
    var backgroundColor: NSColor
    var lineSelectionRect: CGRect?
    var lineSelectionColor: NSColor
    var pageGuideFrame: CGRect?
    var pageGuideHairlineWidth: CGFloat
    var pageGuideHairlineColor: NSColor
    var pageGuideShadingColor: NSColor
    var showsPageGuideShading: Bool
    /// Full-width line bands in content space (``TextView/lineBackgrounds``), over the line selection.
    var lineBackgroundFills: [LineBackgroundFill] = []
    /// Horizontal hairlines in content space, painted with the page-guide hairline.
    var methodSeparatorFrames: [CGRect]
    var methodSeparatorColor: NSColor
    /// Vertical indentation guides in content space (``TextView/showsIndentGuides``).
    var indentGuideFrames: [CGRect] = []
    var indentGuideColor: NSColor = .clear
    var appearance: NSAppearance?
    var colorSpace: NSColorSpace
}

struct LineFragmentPaintSpec {
    var id: LineFragmentID
    var lineID: DocumentLineNodeID
    /// The frame of the fragment's text. A line-start chip sits in the `leadingInset` to its left.
    var frame: CGRect
    /// Room left of `frame` for a line-start inlay chip (`LineFragment.leadingInset`).
    var leadingInset: CGFloat = 0
    var line: CTLine
    var descent: CGFloat
    var baseSize: CGSize
    var scaledSize: CGSize
    var decorations: LineFragmentDecorations
    /// Font used when a `CTRun` carries no `.font` attribute. `LayoutManager` supplies `theme.font`.
    var fallbackFont: CTFont
    /// Color used when a `CTRun` carries no `.foregroundColor` attribute (`theme.textColor`).
    var fallbackColor: NSColor
    /// Appearance to resolve dynamic colors against; the Metal backend needs it off the render pass.
    var appearance: NSAppearance?
    /// Output color space selected from the attached window/screen.
    var colorSpace: NSColorSpace = .sRGB
    /// Monotonic identity for `line`, immune to `CTLine` pointer reuse (`LineFragment.revision`).
    /// Metal keys its glyph-extraction cache on this instead of `ObjectIdentifier(line)`.
    var lineRevision: UInt64
    /// `true` when `line` was typeset before syntax highlighting completed, i.e. its colors are
    /// still `fallbackColor` rather than the eventual syntax colors. Metal holds the previously
    /// extracted (colored) glyphs instead of baking this provisional state to the screen.
    var isSyntaxHighlightPending: Bool = false
}

struct LineFragmentDecorations {
    var highlighted: [HighlightedRangeFragment]
    var markedRange: NSRange?
    var markedColor: NSColor
    var markedRadius: CGFloat
    var unfocusedAlpha: CGFloat
    var focusedRanges: [NSRange]
    var foldPlaceholder: String?
    var foldPlaceholderColor: NSColor = .secondaryLabelColor
    var foldPlaceholderBackgroundColor: NSColor = .quaternaryLabelColor
    /// Inlay hints inside this fragment (line-local offsets), drawn in the room reserved before
    /// the character each precedes.
    var inlayHints: [LineInlayHint] = []
    /// Fragment-local end of the fragment's character range (`LineFragment.range.upperBound`); with
    /// `endsWithLineBreak` it decides whether a `.standard` highlight extends to the canvas edge.
    var fragmentRangeUpperBound: Int = 0
    /// Line-local index of the typesetter string's first character. Zero unless the line was windowed.
    var typesetterOrigin: Int = 0
    var endsWithLineBreak: Bool = false
    /// Resolved invisible-character markers for this fragment (empty when the feature is off). The
    /// Metal backend does not read `InvisibleCharacterConfiguration`; `LayoutManager` resolves it.
    var invisibles: InvisibleCharacterLayout = .empty
    var invisibleFont: NSFont = .systemFont(ofSize: 12)
    var invisibleTextColor: NSColor = .label
    var invisibleWarningColor: NSColor = .systemRed
}

extension InvisibleCharacterLayout: Equatable {
    static func == (lhs: InvisibleCharacterLayout, rhs: InvisibleCharacterLayout) -> Bool {
        guard lhs.warnings == rhs.warnings, lhs.symbols.count == rhs.symbols.count else {
            return false
        }
        return zip(lhs.symbols, rhs.symbols).allSatisfy { left, right in
            left.string == right.string
                && left.x == right.x
                && left.isEndOfLine == right.isEndOfLine
                && ((left.color?.isEqual(right.color) == true)
                    || (left.color == nil && right.color == nil))
        }
    }
}

extension LineFragmentDecorations: Equatable {
    static func == (lhs: LineFragmentDecorations, rhs: LineFragmentDecorations) -> Bool {
        lhs.highlighted == rhs.highlighted
            && lhs.markedRange == rhs.markedRange
            && lhs.markedColor.isEqual(rhs.markedColor)
            && lhs.markedRadius == rhs.markedRadius
            && lhs.unfocusedAlpha == rhs.unfocusedAlpha
            && lhs.focusedRanges == rhs.focusedRanges
            && lhs.foldPlaceholder == rhs.foldPlaceholder
            && lhs.foldPlaceholderColor.isEqual(rhs.foldPlaceholderColor)
            && lhs.foldPlaceholderBackgroundColor.isEqual(rhs.foldPlaceholderBackgroundColor)
            && lhs.inlayHints == rhs.inlayHints
            && lhs.fragmentRangeUpperBound == rhs.fragmentRangeUpperBound
            && lhs.typesetterOrigin == rhs.typesetterOrigin
            && lhs.endsWithLineBreak == rhs.endsWithLineBreak
            && lhs.invisibles == rhs.invisibles
            && lhs.invisibleFont == rhs.invisibleFont
            && lhs.invisibleTextColor.isEqual(rhs.invisibleTextColor)
            && lhs.invisibleWarningColor.isEqual(rhs.invisibleWarningColor)
    }
}

/// CG path: today's `ViewReuseQueue` + `LineFragmentView` drawing.
@MainActor
final class CGLinePaintBackend: LinePaintBackend {
    private let reuseQueue = ViewReuseQueue<LineFragmentID, LineFragmentView>()
    private weak var linesContainerView: EditorView?
    private var fragmentLineIDs: [LineFragmentID: DocumentLineNodeID] = [:]

    var trackedFragmentIDs: Set<LineFragmentID> {
        Set(reuseQueue.visibleViews.keys)
    }

    init(linesContainerView: EditorView) {
        self.linesContainerView = linesContainerView
    }

    func lineFragmentView(for id: LineFragmentID) -> LineFragmentView? {
        reuseQueue.visibleViews[id]
    }

    func upsertFragment(_ spec: LineFragmentPaintSpec) {
        fragmentLineIDs[spec.id] = spec.lineID
        let view = reuseQueue.dequeueView(forKey: spec.id)
        if view.superview == nil {
            linesContainerView?.addSubview(view)
        }
        // The view also covers the room of a line-start chip, which the renderer draws in.
        view.frame = spec.leadingInset > 0
            ? CGRect(x: spec.frame.minX - spec.leadingInset, y: spec.frame.minY,
                     width: spec.frame.width + spec.leadingInset, height: spec.frame.height)
            : spec.frame
    }

    func removeFragments(ids: Set<LineFragmentID>) {
        for id in ids {
            fragmentLineIDs.removeValue(forKey: id)
        }
        reuseQueue.enqueueViews(withKeys: ids)
    }

    func invalidateGlyphs(forLineIDs ids: Set<DocumentLineNodeID>) {
        for (fragmentID, lineID) in fragmentLineIDs where ids.contains(lineID) {
            reuseQueue.visibleViews[fragmentID]?.setNeedsDisplay()
        }
    }

    func setViewport(_ viewport: CGRect, canvasFrame: CGRect, scale: CGFloat) {}

    func setCanvasPaintSpec(_ spec: CanvasPaintSpec) {}

    func setNeedsDisplay() {
        for view in reuseQueue.visibleViews.values {
            view.setNeedsDisplay()
        }
    }

    func compactInstanceBuffers() {}

    func invalidateForLineStructureChange() {}

    func isPaintCurrent(for ids: [LineFragmentID]) -> Bool {
        true
    }
}
