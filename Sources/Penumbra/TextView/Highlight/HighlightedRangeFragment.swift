import Foundation
@preconcurrency import AppKit

final class HighlightedRangeFragment: Equatable {
    let range: NSRange
    let containsStart: Bool
    let containsEnd: Bool
    let color: NSColor
    let cornerRadius: CGFloat
    let style: HighlightStyle
    let tokenEffect: ThemeHighlightStyle.Effect?
    let isInactive: Bool
    var roundedCorners: RectCorner {
        if containsStart && containsEnd {
            return .allCorners
        } else if containsStart {
            return [.topLeft, .bottomLeft]
        } else if containsEnd {
            return [.topRight, .bottomRight]
        } else {
            return []
        }
    }

    init(range: NSRange,
         containsStart: Bool,
         containsEnd: Bool,
         color: NSColor,
         cornerRadius: CGFloat,
         style: HighlightStyle = .standard,
         isInactive: Bool = false, tokenEffect: ThemeHighlightStyle.Effect? = nil) {
        self.tokenEffect = tokenEffect
        self.range = range
        self.containsStart = containsStart
        self.containsEnd = containsEnd
        self.color = color
        self.cornerRadius = cornerRadius
        self.style = style
        self.isInactive = isInactive
    }
}

extension HighlightedRangeFragment {
    static func == (lhs: HighlightedRangeFragment, rhs: HighlightedRangeFragment) -> Bool {
        lhs.range == rhs.range
        && lhs.containsStart == rhs.containsStart
        && lhs.containsEnd == rhs.containsEnd
        && lhs.color == rhs.color
        && lhs.cornerRadius == rhs.cornerRadius
        && lhs.style == rhs.style
        && lhs.tokenEffect == rhs.tokenEffect
        && lhs.isInactive == rhs.isInactive
    }
}
