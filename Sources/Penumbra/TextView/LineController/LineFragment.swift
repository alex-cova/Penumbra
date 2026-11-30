import CoreText
import Foundation

struct LineFragmentID: Identifiable, Hashable {
    let id: String

    init(lineId: String, lineFragmentIndex: Int) {
        self.id = "\(lineId)[\(lineFragmentIndex)]"
    }
}

extension LineFragmentID: CustomDebugStringConvertible {
    var debugDescription: String {
        id
    }
}

/// Process-wide monotonic counter for `LineFragment.revision`. `CTLine` identity (`ObjectIdentifier`)
/// is not safe to cache against: a re-typeset frees the old `CTLine` and CoreFoundation readily
/// reuses that address for the next allocation, so a brand-new (differently colored) `CTLine` can
/// alias a just-freed one and defeat a pointer-identity cache key (`GlyphExtractCacheKey`).
private let lineFragmentRevisionCounter = LineFragmentRevisionCounter()

private final class LineFragmentRevisionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

final class LineFragment {
    /// ID of the line fragment.
    let id: LineFragmentID
    /// Index of the line fragment within the line.
    let index: Int
    /// The range of the visible characters.
    ///
    /// This range does not contain the hidden characters as defined by ``hiddenLength``.
    let visibleRange: NSRange
    /// The length of the hidden characters.
    ///
    /// Hidden characters are whitespace characters that would be placed at the beginning of the next line fragment if they were rendered. We hide these to align with the behavior of UITextView and NSTextView.
    let hiddenLength: Int
    /// The underlying line.
    let line: CTLine
    /// Monotonic identity for `line`, unique per typeset — unlike `ObjectIdentifier(line)`, never
    /// reused across a `CTLine`'s lifetime. See `lineFragmentRevisionCounter`.
    let revision: UInt64
    /// The lenth of the descent.
    let descent: CGFloat
    /// The non-scaled height of the line fragment.
    let baseSize: CGSize
    /// The scaled height of the line fragment.
    ///
    /// This takes the line height mulitplier into account.
    let scaledSize: CGSize
    /// The y-position of the line fragment.
    ///
    /// This is relative to the beginning of the line.
    let yPosition: CGFloat
    /// Line-local index of typesetter-string index 0. Zero when the fragment's line was typeset
    /// from its first character. A very long line typesets a window, and Core Text indexes are
    /// into that window.
    let typesetterOrigin: Int
    /// Room before the text for a line-start inlay chip. Only the line's first fragment has any. It
    /// is part of the fragment's width, and the text is drawn this far from the fragment's left edge.
    let leadingInset: CGFloat
    /// Entire range of the line fragment.
    ///
    /// The range also contains the ``hiddenLength`` of the line fragment. That is, the visible content of the line fragment is placed in the range `range.location` to `range.length - hiddenLength`.
    var range: NSRange {
        NSRange(location: visibleRange.location, length: visibleRange.length + hiddenLength)
    }

    convenience init(
        id: LineFragmentID,
        index: Int,
        visibleRange: NSRange,
        line: CTLine,
        descent: CGFloat,
        baseSize: CGSize,
        scaledSize: CGSize,
        yPosition: CGFloat,
        leadingInset: CGFloat = 0,
        typesetterOrigin: Int = 0
    ) {
        self.init(
            id: id,
            index: index,
            visibleRange: visibleRange,
            hiddenLength: 0,
            line: line,
            revision: lineFragmentRevisionCounter.next(),
            descent: descent,
            baseSize: baseSize,
            scaledSize: scaledSize,
            yPosition: yPosition,
            leadingInset: leadingInset,
            typesetterOrigin: typesetterOrigin
        )
    }

    private init(
        id: LineFragmentID,
        index: Int,
        visibleRange: NSRange,
        hiddenLength: Int,
        line: CTLine,
        revision: UInt64,
        descent: CGFloat,
        baseSize: CGSize,
        scaledSize: CGSize,
        yPosition: CGFloat,
        leadingInset: CGFloat,
        typesetterOrigin: Int
    ) {
        self.leadingInset = leadingInset
        self.typesetterOrigin = typesetterOrigin
        self.id = id
        self.index = index
        self.visibleRange = visibleRange
        self.hiddenLength = hiddenLength
        self.line = line
        self.revision = revision
        self.descent = descent
        self.baseSize = baseSize
        self.scaledSize = scaledSize
        self.yPosition = yPosition
    }

    func withHiddenLength(_ hiddenLength: Int) -> LineFragment {
        Self(
            id: id,
            index: index,
            visibleRange: visibleRange,
            hiddenLength: hiddenLength,
            line: line,
            revision: revision,
            descent: descent,
            baseSize: baseSize,
            scaledSize: scaledSize,
            yPosition: yPosition,
            leadingInset: leadingInset,
            typesetterOrigin: typesetterOrigin
        )
    }

    /// Index in the typesetter string for a line-local offset. Equal to `lineLocal` when the line
    /// was typeset from its start.
    func typesetterStringIndex(_ lineLocal: Int) -> Int {
        lineLocal - typesetterOrigin
    }

    func offsetForStringIndex(_ lineLocal: Int) -> CGFloat {
        CTLineGetOffsetForStringIndex(line, typesetterStringIndex(lineLocal), nil)
    }

    func caretLocation(forLineLocalLocation lineLocalLocation: Int) -> Int? {
        let lineFragmentLocalLocation = lineLocalLocation - range.location
        guard lineFragmentLocalLocation >= 0 && lineFragmentLocalLocation <= range.length else {
            return nil
        }
        return min(lineLocalLocation, visibleRange.upperBound)
    }

    func caretRange(forLineLocalRange lineLocalRange: NSRange) -> NSRange? {
        guard let lowerBound = caretLocation(forLineLocalLocation: lineLocalRange.lowerBound) else {
            return nil
        }
        guard let upperBound = caretLocation(forLineLocalLocation: lineLocalRange.upperBound) else {
            return nil
        }
        return NSRange(location: lowerBound, length: upperBound - lowerBound)
    }
}

extension LineFragment: CustomDebugStringConvertible {
    var debugDescription: String {
        "[LineFragment id=\(id) descent=\(descent) baseSize=\(baseSize) scaledSize=\(scaledSize) yPosition=\(yPosition)]"
    }
}
