import Foundation

/// A set of selections in document order: each range, whether its head is at its start, and which one is
/// primary. See `docs/audit/text-editing/04-EDITING_CONTRACT.md`.
struct SelectionSet: Equatable {
    private(set) var ranges: [NSRange] = []
    /// Parallel to `ranges`. True when the anchor is the range's end; always false for a caret.
    private(set) var reversed: [Bool] = []
    private(set) var primaryIndex = 0

    static let empty = SelectionSet()

    private init() {}

    /// Normalizes `ranges`: sorts them, drops duplicates and merges per ``shouldMerge(_:_:)``.
    /// `primaryIndex` is an index into `ranges` as given; the primary is then whichever range holds it.
    init(_ ranges: [NSRange], reversed: [Bool]? = nil, primaryIndex: Int = 0, mergingTouching: Bool = false) {
        guard !ranges.isEmpty else { return }
        precondition(reversed == nil || reversed?.count == ranges.count)
        let clamped = ranges.map { NSRange(location: max($0.location, 0), length: max($0.length, 0)) }
        let primary = min(max(primaryIndex, 0), clamped.count - 1)
        func precedes(_ a: Int, _ b: Int) -> Bool {
            clamped[a].location != clamped[b].location
                ? clamped[a].location < clamped[b].location
                : clamped[a].length < clamped[b].length
        }
        var order = Array(clamped.indices)
        // Nearly every caller already has document order.
        if zip(order, order.dropFirst()).contains(where: { precedes($1, $0) }) {
            order.sort(by: precedes)
        }
        self.ranges.reserveCapacity(order.count)
        self.reversed.reserveCapacity(order.count)
        for index in order {
            let range = clamped[index]
            let isReversed = range.length > 0 && (reversed?[index] ?? false)
            if let last = self.ranges.last,
               Self.shouldMerge(last, range) || (mergingTouching && last.upperBound == range.location) {
                let slot = self.ranges.count - 1
                let end = max(last.upperBound, range.upperBound)
                // The direction of the primary when it takes part, else of the first; a caret has none.
                if range.length > 0, last.length == 0 || index == primary {
                    self.reversed[slot] = isReversed
                }
                self.ranges[slot] = NSRange(location: last.location, length: end - last.location)
            } else {
                self.ranges.append(range)
                self.reversed.append(isReversed)
            }
            if index == primary {
                self.primaryIndex = self.ranges.count - 1
            }
        }
    }

    /// Whether `next`, which does not start before `previous`, joins it: they overlap, start together, or
    /// `next` is a caret at the end of `previous`. Ranges that only touch stay separate, so adjacent
    /// matches (`aa` in `aaaa`) can each be replaced.
    private static func shouldMerge(_ previous: NSRange, _ next: NSRange) -> Bool {
        next.location < previous.upperBound
            || next.location == previous.location
            || (next.length == 0 && next.location == previous.upperBound)
    }

    var primary: NSRange? {
        ranges.indices.contains(primaryIndex) ? ranges[primaryIndex] : ranges.first
    }

    /// The fixed end and the moving end of each selection.
    var ends: [SelectionEnds] {
        zip(ranges, reversed).map { range, reversed in
            reversed
                ? SelectionEnds(anchor: range.upperBound, active: range.location)
                : SelectionEnds(anchor: range.location, active: range.upperBound)
        }
    }
}

/// Manages multiple carets and/or ranges for multi-cursor and block editing.
final class MultiSelectionController {
    private(set) var current = SelectionSet.empty

    /// Caret-set history (add-cursor / clone-caret / occurrence operations), independent of the
    /// document's undo stack. Used to implement "undo last caret" (⌘U) without touching text.
    private var history: [SelectionSet] = []
    private let historyLimit = 32

    var selections: [NSRange] { current.ranges }
    var primaryIndex: Int { current.primaryIndex }

    var hasMultipleSelections: Bool {
        selections.count > 1
    }

    var primarySelection: NSRange? {
        current.primary
    }

    func setSelections(_ ranges: [NSRange], reversed: [Bool]? = nil, primaryIndex: Int = 0) {
        current = SelectionSet(ranges, reversed: reversed, primaryIndex: primaryIndex)
    }

    func set(_ selections: SelectionSet) {
        current = selections
    }

    /// The normal form of `ranges`. `mergingTouching` also joins ranges that only touch, for callers that
    /// want the covered text rather than separate selections.
    static func normalize(_ ranges: [NSRange], mergingTouching: Bool = false) -> [NSRange] {
        SelectionSet(ranges, mergingTouching: mergingTouching).ranges
    }

    var isMultiCaretMode: Bool {
        selections.count > 1 && selections.allSatisfy { $0.length == 0 }
    }

    var isMultiRangeSelectionMode: Bool {
        selections.count > 1 && selections.allSatisfy { $0.length > 0 }
    }

    // MARK: - Caret-set history

    func pushHistory() {
        history.append(current)
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
    }

    @discardableResult
    func undoLastCaretChange() -> Bool {
        guard let previous = history.popLast() else {
            return false
        }
        current = previous
        return true
    }

    func clearHistory() {
        history.removeAll()
    }
}
