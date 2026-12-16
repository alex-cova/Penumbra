import CoreGraphics
import Foundation

/// How a Markdown table's columns share the width it has. Pure, so the rules are tested without a view.
///
/// Every column wants its natural width (its widest cell on one line). When they all fit, each gets that.
/// When they do not, a column gives up width down to its floor, in proportion to how much it has to give,
/// so a long description wraps while a short numeric column stays whole. When even the floors do not fit
/// the table is as wide as they are, and the caller scrolls it sideways.
enum IDEAgentTableColumns {
    /// What a text column may be squeezed to: enough for a few words per line.
    static let textFloor: CGFloat = 96

    struct Result: Equatable {
        var widths: [CGFloat]
        /// The columns need more than the width offered: the table scrolls horizontally.
        var overflows: Bool

        var total: CGFloat { widths.reduce(0, +) }
    }

    /// `natural` is each column's width with no wrapping, `floors` the least each may take (never more than
    /// its natural width), `available` the width the table may use.
    static func widths(natural: [CGFloat], floors: [CGFloat], available: CGFloat) -> Result {
        let floors = zip(natural, floors).map { min($0, $1) }
        let naturalTotal = natural.reduce(0, +)
        if naturalTotal <= available {
            return Result(widths: natural, overflows: false)
        }
        let floorTotal = floors.reduce(0, +)
        if floorTotal >= available {
            return Result(widths: floors, overflows: floorTotal > available)
        }
        let spare = available - floorTotal
        let wants = zip(natural, floors).map { $0 - $1 }
        let wanted = wants.reduce(0, +)
        let widths = zip(floors, wants).map { $0 + spare * $1 / wanted }
        return Result(widths: widths, overflows: false)
    }

    /// The floor of a column: its natural width for numbers (so a figure never wraps or truncates), else
    /// `textFloor`.
    static func floor(natural: CGFloat, isNumeric: Bool) -> CGFloat {
        isNumeric ? natural : min(natural, textFloor)
    }

    /// Whether every filled cell of a column is a number, so the column reads right-aligned unless the
    /// table says otherwise. Currency signs, thousands separators and a trailing percent sign are allowed.
    static func isNumeric(_ column: [String]) -> Bool {
        let filled = column.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return !filled.isEmpty && filled.allSatisfy(isNumber)
    }

    private static func isNumber(_ cell: String) -> Bool {
        var text = Substring(cell)
        if let sign = text.first, "+-−".contains(sign) { text = text.dropFirst() }
        if let currency = text.first, "$€£¥".contains(currency) { text = text.dropFirst() }
        if text.hasSuffix("%") { text = text.dropLast() }
        let digits = text.filter { $0 != "," && $0 != "_" }
        return !digits.isEmpty && Double(digits) != nil
    }
}
