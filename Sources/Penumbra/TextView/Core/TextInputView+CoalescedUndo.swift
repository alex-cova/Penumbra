import Foundation

/// The inverse edits of a multi-site edit (one caret each), kept together so the whole edit undoes
/// and redoes as **one** action instead of one action per caret.
///
/// Why: each per-caret undo action used to put the full caret set back
/// (`applySelectedRanges`), so undoing N carets snapped and normalized N sets of N carets. At 1,000
/// carets that was about 6 s of the main thread (profile in
/// `docs/audit/text-editing/PERFORMANCE_BASELINE.md`). Here the inverses replay in one pass and the
/// selection is applied once.
final class CoalescedUndoRecord {
    struct Inverse {
        let range: NSRange
        let text: String
    }

    /// In the order the edits were applied; they undo last-first.
    var inverses: [Inverse] = []
    var payloadBytes = 0
    var actionName: String = L10n.Undo.ActionName.typing
    /// The selections this record puts back when it runs. The record registered by an undo (the redo)
    /// restores the selections that were current when the undo ran, so undo followed by redo returns
    /// to exactly the state before the undo, as single edits always did.
    let restore: [NSRange]
    let restorePrimaryIndex: Int

    init(restore: [NSRange], restorePrimaryIndex: Int) {
        self.restore = restore
        self.restorePrimaryIndex = restorePrimaryIndex
    }
}

extension TextInputView {
    /// Starts collecting the inverses of the edits made until `endCoalescedUndo`. Returns false, and
    /// collects nothing new, when a collection is already open (the outer one owns the step).
    @discardableResult
    func beginCoalescedUndo(restore: [NSRange], primaryIndex: Int) -> Bool {
        guard coalescedUndo == nil else { return false }
        coalescedUndo = CoalescedUndoRecord(restore: restore, restorePrimaryIndex: primaryIndex)
        beginBatchedSelectionOverlayUpdates()
        return true
    }

    /// Registers what `beginCoalescedUndo` collected as one undo action.
    /// Call it while the undo group of the edit is still open.
    func endCoalescedUndo(started: Bool) {
        guard started, let record = coalescedUndo else { return }
        coalescedUndo = nil
        performDeferredStructureRelayout()
        endBatchedSelectionOverlayUpdates()
        guard !record.inverses.isEmpty else { return }
        registerCoalescedUndo(record)
    }

    private func registerCoalescedUndo(_ record: CoalescedUndoRecord) {
        timedUndoManager.beginUndoGrouping()
        timedUndoManager.setActionName(record.actionName)
        timedUndoManager.registerUndo(withTarget: self) { textInputView in
            textInputView.replayCoalescedUndo(record)
        }
        timedUndoManager.notePayloadBytes(record.payloadBytes)
    }

    /// Runs a record: undoes its edits last-first, registers the opposite action (one record again),
    /// and applies the selection once.
    private func replayCoalescedUndo(_ record: CoalescedUndoRecord) {
        imeMarkedRange = nil
        let counterpart = CoalescedUndoRecord(restore: selectedRanges, restorePrimaryIndex: multiSelectionController.primaryIndex)
        counterpart.actionName = record.actionName
        let outer = coalescedUndo
        coalescedUndo = counterpart
        beginBatchedSelectionOverlayUpdates()
        for inverse in record.inverses.reversed() {
            replaceText(in: inverse.range, with: inverse.text, updateSelection: false)
        }
        if outer == nil { performDeferredStructureRelayout() }
        endBatchedSelectionOverlayUpdates()
        coalescedUndo = outer
        delegate?.textInputViewDidChange(self)
        if !counterpart.inverses.isEmpty {
            registerCoalescedUndo(counterpart)
        }
        applySelectedRanges(record.restore, primaryIndex: record.restorePrimaryIndex, notifyDelegate: false)
        setNeedsLayout()
    }
}

/// Collects the carets a bottom-up multi-site edit leaves behind. Sites are edited from the end of the
/// document towards its start, so an edit shifts every caret recorded before it (they sit below it in
/// the document) by its length change. Shifting each of them per edit was O(carets²); this keeps a running
/// total and applies each caret's share once, in `ranges`.
struct CaretShiftAccumulator {
    private var carets: [NSRange] = []
    /// The running total of length changes after each caret was recorded (that caret's own edit included).
    private var totalAtRecord: [Int] = []
    private var total = 0

    /// A caret in final coordinates for every edit made before it; later edits move it.
    mutating func append(_ caret: NSRange, afterEditChangingLengthBy delta: Int) {
        total += delta
        carets.append(caret)
        totalAtRecord.append(total)
    }

    /// A caret that no edit moves, not even the ones that follow.
    mutating func appendFinal(_ caret: NSRange) {
        carets.append(caret)
        totalAtRecord.append(Int.min)
    }

    var ranges: [NSRange] {
        var result: [NSRange] = []
        result.reserveCapacity(carets.count)
        for (caret, recorded) in zip(carets, totalAtRecord) {
            let shift = recorded == Int.min ? 0 : total - recorded
            result.append(NSRange(location: caret.location + shift, length: caret.length))
        }
        return result
    }
}
