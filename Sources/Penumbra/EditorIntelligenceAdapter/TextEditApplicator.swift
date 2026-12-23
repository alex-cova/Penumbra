@preconcurrency import AppKit
import EditorIntelligence

/// Applies EIP text edits to a live `TextView`, preserving offsets by applying from end to start.
@MainActor
public enum TextEditApplicator {
    /// Why ``apply(_:in:actionName:)`` refused, for the user.
    public static let composingMessage = "Finish the text you are composing, then try again."

    /// Applies `edits` from end to start in one undo group, then restores the caret set that was
    /// active beforehand — shifted through each edit's own length delta, and clamped to an edit's
    /// start when it fell inside that edit's range — instead of leaving whatever single caret the
    /// last individual `replace` call happened to land. Without this, a multi-cursor/block
    /// selection would collapse to one caret every time a formatter or code action ran.
    ///
    /// `actionName` names the undo group (Edit ▸ Undo <name>), which is also how a host recognises the group as the one
    /// a refactoring made.
    ///
    /// While an input method holds marked text (``TextView/isComposingText``) nothing is applied and the result is
    /// `false`: the edits' offsets were computed before the composition changed the text, and replacing text under
    /// the composition would corrupt or commit it. The caller may retry once composition ends.
    @discardableResult
    public static func apply(_ edits: [EditorIntelligence.TextEdit], in textView: TextView, actionName: String? = nil) -> Bool {
        guard !edits.isEmpty else {
            return true
        }
        return apply(replacements: edits.map { (nsRange(for: $0.range, in: textView), $0.replacement) }, in: textView, actionName: actionName)
    }

    /// Applies replacements given as UTF-16 ranges of the text as it is now, last to first, as one
    /// undo step, with the selections following as in ``apply(_:in:)``. The ranges must not overlap.
    /// Refused (returns `false`) while an input method is composing; see ``apply(_:in:actionName:)``.
    @discardableResult
    public static func apply(replacements: [(range: NSRange, text: String)], in textView: TextView, actionName: String? = nil) -> Bool {
        guard !replacements.isEmpty else {
            return true
        }
        guard !textView.isComposingText else {
            return false
        }
        let originalSelections = textView.selectedRanges
        let sorted = replacements.sorted { $0.range.location > $1.range.location }
        // One explicit step: a plain group would join a typing group still open on the timed undo manager (undoing
        // these edits would also undo what was typed before them), and an edit inside that isolates its own step
        // must not split this one.
        var adjustedSelections = originalSelections
        func applyAll() {
            for replacement in sorted {
                let range = replacement.range
                let delta = (replacement.text as NSString).length - range.length
                textView.replace(range, withText: replacement.text)
                adjustedSelections = adjustedSelections.map { selection in
                    if selection.location >= range.upperBound {
                        return NSRange(location: selection.location + delta, length: selection.length)
                    } else if selection.location >= range.location {
                        // The selection fell inside the edited range — clamp to its start rather
                        // than leave it pointing at whatever content now occupies that offset.
                        return NSRange(location: range.location, length: 0)
                    } else {
                        return selection
                    }
                }
            }
            if let actionName { textView.undoManager?.setActionName(actionName) }
        }
        if let timed = textView.undoManager as? TimedUndoManager {
            timed.performUndoStep { applyAll() }
        } else {
            textView.undoManager?.beginUndoGrouping()
            applyAll()
            textView.undoManager?.endUndoGrouping()
        }
        if adjustedSelections != originalSelections || adjustedSelections.count > 1 {
            textView.selectedRanges = adjustedSelections
        }
        return true
    }

    /// `range` after `edits`, which are in the text's original UTF-16 coordinates and do not overlap.
    /// An edit moves the range when its end is at or before the range's start. The delta is the
    /// sum of those edits, so the order they are applied in does not matter.
    public static func shifted(_ range: NSRange, by edits: [EditorIntelligence.TextEdit]) -> NSRange {
        var delta = 0
        for edit in edits where edit.range.end.utf16Offset <= range.location {
            let oldLength = edit.range.end.utf16Offset - edit.range.start.utf16Offset
            delta += (edit.replacement as NSString).length - oldLength
        }
        return NSRange(location: range.location + delta, length: range.length)
    }

    public static func nsRange(for textRange: EditorIntelligence.TextRange, in textView: TextView) -> NSRange {
        let start = position(for: textRange.start, in: textView)
        let end = position(for: textRange.end, in: textView)
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func position(for textPosition: TextPosition, in textView: TextView) -> Int {
        let location = TextLocation(lineNumber: textPosition.line, column: textPosition.column)
        return textView.location(atLSP: location) ?? textPosition.utf16Offset
    }
}
