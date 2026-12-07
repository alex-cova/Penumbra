import Foundation
import JavaIntelligence

/// A selection in the Gradle console, held as bytes of the merged raw log. The rendered text is
/// only a 16 KiB viewport, so the selection cannot live in it: it survives paging, new output and
/// the viewport being replaced, and it is what Copy and Export Selection read.
struct IDEGradleLogSelection: Equatable, Sendable {
    /// The end that stays put when the selection is extended.
    var anchor: UInt64
    var head: UInt64

    var range: Range<UInt64> { min(anchor, head)..<max(anchor, head) }
    var byteCount: UInt64 { range.count > 0 ? UInt64(range.count) : 0 }
    var isEmpty: Bool { anchor == head }

    init(anchor: UInt64, head: UInt64) {
        self.anchor = anchor
        self.head = head
    }

    init?(range: Range<UInt64>) {
        guard !range.isEmpty else { return nil }
        self.init(anchor: range.lowerBound, head: range.upperBound)
    }

    /// The whole log as it is now; output that arrives later is not part of it.
    static func all(of bytes: UInt64) -> IDEGradleLogSelection? {
        bytes > 0 ? IDEGradleLogSelection(anchor: 0, head: bytes) : nil
    }

    /// Moves the head to `raw`, keeping the anchor.
    func extended(to raw: UInt64) -> IDEGradleLogSelection {
        IDEGradleLogSelection(anchor: anchor, head: raw)
    }
}

/// What a console view needs to host a byte selection. `IDEProjectConsoleView` takes it optionally,
/// so the other consoles keep AppKit's own page-local selection.
struct IDEConsoleByteSelection {
    /// Read live: a drag changes the selection faster than SwiftUI hands the view a new value.
    var current: () -> IDEGradleLogSelection?
    /// The raw bytes the loaded text covers.
    var pageBytes: Range<UInt64>
    var canPage: (_ forward: Bool) -> Bool
    var onChange: (IDEGradleLogSelection?) -> Void
    var onSelectAll: () -> Void
    var onCopy: () -> Void
    var onExport: () -> Void
    /// Moves the viewport to the next or previous page, keeping the selection.
    var onPage: (_ forward: Bool) -> Void
    var onDragging: (Bool) -> Void

    var selection: IDEGradleLogSelection? { current() }
}

/// The two-way map between the rendered text of one page and raw log bytes.
///
/// The rendered text is the "earlier lines not shown" notice (`noticeLength` UTF-16 units), then every
/// line followed by one `\n`. Lines with no source (notes the app wrote) have no bytes: a boundary in
/// one snaps to its sourced neighbour. Where stdout and stderr interleave, display order is not byte
/// order, so a selection is the byte range between its two ends, and its highlight is every
/// character of the page that range contains.
struct IDEGradleLogPageMap {
    private struct Entry {
        let start: Int
        let text: String
        let count: Int
        let source: GradleDisplayLine.Source?
    }

    private let entries: [Entry]
    let utf16Length: Int
    let bytes: Range<UInt64>

    /// The span of rendered text that has bytes behind it: from the first sourced line to the end of the last.
    var sourcedUTF16Range: Range<Int>? {
        guard let first = entries.first(where: { $0.source != nil }),
              let last = entries.last(where: { $0.source != nil }) else { return nil }
        return first.start..<(last.start + last.count + 1)
    }

    init(lines: [IDEProjectConsoleLog.Line], noticeLength: Int, bytes: Range<UInt64>) {
        var position = noticeLength
        var entries: [Entry] = []
        entries.reserveCapacity(lines.count)
        for line in lines {
            let text = line.text
            let count = text.utf16.count
            var source: GradleDisplayLine.Source?
            if case .process(let output) = line { source = output.source }
            entries.append(Entry(start: position, text: text, count: count, source: source))
            position += count + 1
        }
        self.entries = entries
        self.utf16Length = position
        self.bytes = bytes
    }

    /// The characters of the page that the byte range contains, or nil when none of it is on the page.
    func nsRange(for raw: Range<UInt64>) -> NSRange? {
        var lower: Int?
        var upper: Int?
        for entry in entries {
            guard let source = entry.source,
                  raw.lowerBound < source.rawRange.upperBound, raw.upperBound > source.rawRange.lowerBound else { continue }
            let first = source.keptOffset(atRaw: max(raw.lowerBound, source.rawRange.lowerBound))
            let last = source.keptOffset(atRaw: min(raw.upperBound, source.rawRange.upperBound))
            let coversBreak = raw.upperBound >= source.rawRange.upperBound
            guard first < last || coversBreak else { continue }
            let start = entry.start + Self.utf16Offset(in: entry.text, kept: first, roundUp: false)
            let end = coversBreak
                ? entry.start + entry.count + 1
                : entry.start + Self.utf16Offset(in: entry.text, kept: last, roundUp: true)
            lower = min(lower ?? start, start)
            upper = max(upper ?? end, end)
        }
        guard let lower, let upper else { return nil }
        return NSRange(location: lower, length: min(upper, utf16Length) - lower)
    }

    /// The bytes behind a range of the rendered text, or nil for an empty range.
    func rawRange(for range: NSRange) -> Range<UInt64>? {
        guard range.length > 0 else { return nil }
        let first = boundary(atUTF16: range.location, isEnd: false)
        let last = boundary(atUTF16: range.location + range.length, isEnd: true)
        let result = min(first, last)..<max(first, last)
        return result.isEmpty ? nil : result
    }

    /// The raw offset at a position between two characters of the rendered text.
    func boundary(atUTF16 position: Int, isEnd: Bool) -> UInt64 {
        guard let index = entryIndex(containing: position) else { return bytes.lowerBound }
        let entry = entries[index]
        guard let source = entry.source else {
            if isEnd {
                return entries[..<index].last(where: { $0.source != nil })?.source?.rawRange.upperBound ?? bytes.lowerBound
            }
            return entries[(index + 1)...].first(where: { $0.source != nil })?.source?.rawRange.lowerBound ?? bytes.upperBound
        }
        let offset = position - entry.start
        if offset > entry.count { return source.rawRange.upperBound }
        if isEnd, offset == 0, index > 0, let previous = entries[index - 1].source {
            return previous.rawRange.upperBound
        }
        return source.rawOffset(atKept: Self.keptOffset(in: entry.text, utf16: offset), edge: isEnd ? .end : .start)
    }

    private func entryIndex(containing position: Int) -> Int? {
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].start <= position { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? low - 1 : nil
    }

    /// UTF-16 units of `text` before the kept byte `kept`; a byte inside a character rounds to
    /// the character (down for a start, up for an end).
    static func utf16Offset(in text: String, kept: Int, roundUp: Bool) -> Int {
        var utf8 = 0, utf16 = 0
        for scalar in text.unicodeScalars {
            let width = UTF8.width(scalar)
            if utf8 + width > kept {
                return utf8 == kept || !roundUp ? utf16 : utf16 + scalar.utf16.count
            }
            utf8 += width
            utf16 += scalar.utf16.count
        }
        return utf16
    }

    static func keptOffset(in text: String, utf16 offset: Int) -> Int {
        var utf8 = 0, units = 0
        for scalar in text.unicodeScalars {
            if units >= offset { break }
            units += scalar.utf16.count
            utf8 += UTF8.width(scalar)
        }
        return utf8
    }
}
