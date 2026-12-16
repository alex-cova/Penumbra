import CoreText
import Foundation
@preconcurrency import AppKit

final class LineFragmentController {
    var lineFragment: LineFragment
    private var decorationRevision: UInt64?
    private var tokenDecorations: [HighlightedRangeFragment] = []

    func applyTokenDecorations() {
        if decorationRevision != lineFragment.revision {
            tokenDecorations = TokenDecoration.fragments(for: lineFragment)
            decorationRevision = lineFragment.revision
        }
        TokenDecoration.insert(tokenDecorations, into: &highlightedRangeFragments)
    }

    var markedRange: NSRange?
    var markedTextBackgroundColor: NSColor = .systemFill
    var markedTextBackgroundCornerRadius: CGFloat = 0
    var highlightedRangeFragments: [HighlightedRangeFragment] = []
    var inlayHints: [LineInlayHint] = []
    var unfocusedAlpha: CGFloat = 1
    var focusedRanges: [NSRange] = []
    var foldPlaceholderText: String?
    var foldPlaceholderColor: NSColor = .secondaryLabelColor
    var foldPlaceholderBackgroundColor: NSColor = .quaternaryLabelColor

    func foldPlaceholderRect() -> CGRect? {
        guard let foldPlaceholderText else {
            return nil
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: foldPlaceholderColor,
            .font: NSFont.systemFont(ofSize: 11, weight: .medium)
        ]
        let size = foldPlaceholderText.size(withAttributes: attrs)
        let endOfLineX = CGFloat(CTLineGetTypographicBounds(lineFragment.line, nil, nil, nil)) + lineFragment.leadingInset
        let padding: CGFloat = 4
        return CGRect(
            x: endOfLineX + padding,
            y: (lineFragment.scaledSize.height - size.height) / 2 - 1,
            width: size.width + padding * 2,
            height: size.height + 2
        )
    }

    init(lineFragment: LineFragment) {
        self.lineFragment = lineFragment
    }
}
