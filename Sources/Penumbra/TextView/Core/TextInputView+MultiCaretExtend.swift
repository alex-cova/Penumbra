@preconcurrency import AppKit
import Foundation

/// One selection's fixed end (`anchor`) and the end keyboard navigation moves (`active`).
struct SelectionEnds: Equatable {
    var anchor: Int
    var active: Int

    var range: NSRange {
        NSRange(location: min(anchor, active), length: abs(active - anchor))
    }
}

extension TextInputView {
    /// The anchor and active end of every selection, in document order.
    var currentSelectionEnds: [SelectionEnds] {
        multiSelectionController.current.ends
    }

    /// Extends every selection (⇧/⌥⇧/⌘⇧ + arrows, ⇧Home/End): each active end moves with `move`
    /// while its anchor stays put. Selections that grow into each other merge into one.
    func extendAllSelections(_ move: (Int) -> Int?) {
        endBlockSelectionUnlessSticky()
        let primaryIndex = multiSelectionController.primaryIndex
        let ends = currentSelectionEnds.map { SelectionEnds(anchor: $0.anchor, active: move($0.active) ?? $0.active) }
        applySelectedRanges(ends.map(\.range), reversed: ends.map { $0.active < $0.anchor }, primaryIndex: primaryIndex)
    }

    /// ⇧/⌥⇧/⌘⇧ + arrow with several selections: by character, word or line, per `flags`.
    func extendAllSelections(in direction: EditorTextLayoutDirection, stop: CaretStop?) {
        let textDirection: EditorTextDirection = direction == .left || direction == .up ? .backward : .forward
        if let stop {
            extendAllSelections { caretStopLocation(stop, from: $0, direction: textDirection) }
        } else {
            extendAllSelections { [self] in
                (position(from: IndexedPosition(index: $0), in: direction, offset: 1) as? IndexedPosition)?.index
            }
        }
    }
}
