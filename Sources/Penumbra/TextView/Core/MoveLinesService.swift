import Foundation

/// Swaps rows with the rows next to them.
struct MoveLinesService {
    struct Move: Equatable {
        /// Two edits, with ranges in the text before either: the neighbour's text goes from one side of the
        /// moved rows to the other.
        let edits: [TextInputView.LineEdit]
        /// How far the moved rows' text travels.
        let offset: Int
    }

    let stringView: StringView
    let lineManager: LineManager

    /// - Parameter neighbour: The rows directly above or below `rows`.
    func move(rows: ClosedRange<Int>, past neighbour: ClosedRange<Int>) -> Move {
        let movesDown = neighbour.lowerBound > rows.lowerBound
        let (upper, lower) = movesDown ? (rows, neighbour) : (neighbour, rows)
        let upperStart = lineManager.location(ofRow: upper.lowerBound)
        let upperEnd = lineManager.lineInfo(atRow: upper.upperBound)
        let lowerEnd = lineManager.lineInfo(atRow: lower.upperBound)
        let lowerStart = upperEnd.location + upperEnd.totalLength
        let end = lowerEnd.location + lowerEnd.totalLength
        // The last line of a document has no line break. The one between the two pieces stays between them.
        let separator = lowerEnd.delimiterLength == 0
            ? NSRange(location: upperEnd.location + upperEnd.length, length: upperEnd.delimiterLength)
            : NSRange(location: lowerStart, length: 0)
        let separatorText = text(in: separator)
        if movesDown {
            let moved = text(in: NSRange(location: lowerStart, length: end - lowerStart)) + separatorText
            return Move(edits: [
                .init(range: NSRange(location: upperStart, length: 0), text: moved),
                .init(range: NSRange(location: separator.location, length: end - separator.location), text: "")
            ], offset: moved.utf16.count)
        }
        let moved = separatorText + text(in: NSRange(location: upperStart, length: separator.location - upperStart))
        return Move(edits: [
            .init(range: NSRange(location: upperStart, length: lowerStart - upperStart), text: ""),
            .init(range: NSRange(location: end, length: 0), text: moved)
        ], offset: upperStart - lowerStart)
    }

    private func text(in range: NSRange) -> String {
        stringView.substring(in: range) ?? ""
    }
}
