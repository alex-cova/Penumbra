@preconcurrency import AppKit
import Foundation

extension TextInputView: @preconcurrency NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        applyReplacementRange(replacementRange)
        insertText(Self.text(from: string))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        applyReplacementRange(replacementRange)
        setMarkedText(Self.text(from: string), selectedRange: selectedRange)
    }

    func selectedRange() -> NSRange {
        if let selection = selection {
            return selection
        } else {
            return NSRange(location: 0, length: 0)
        }
    }

    func markedRange() -> NSRange {
        if let imeMarkedRange = imeMarkedRange {
            return imeMarkedRange
        } else {
            return NSRange(location: NSNotFound, length: 0)
        }
    }

    func hasMarkedText() -> Bool {
        imeMarkedRange != nil
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange actualRangePtr: NSRangePointer?) -> NSAttributedString? {
        let clamped = clampedTextRange(range)
        guard clamped.length > 0, let substring = stringView.substring(in: clamped) else {
            actualRangePtr?.pointee = NSRange(location: min(max(range.location, 0), stringView.length), length: 0)
            return NSAttributedString(string: "")
        }
        actualRangePtr?.pointee = clamped
        return NSAttributedString(string: substring)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange actualRangePtr: NSRangePointer?) -> NSRect {
        actualRangePtr?.pointee = range
        var rect = caretRect(at: range.location)
        if rect.width == 0 {
            rect.size.width = 1
        }
        guard let window = window else {
            return rect
        }
        let windowRect = convert(rect, to: nil)
        return window.convertToScreen(windowRect)
    }

    func characterIndex(for point: NSPoint) -> Int {
        // `point` is in screen coordinates. `convert(_:from: nil)` treats it as a window point,
        // so an index inside `firstRect` landed past the character and a point far outside the
        // window landed at 0.
        let windowPoint = window?.convertPoint(fromScreen: point) ?? point
        let localPoint = convert(windowPoint, from: nil)
        guard bounds.contains(localPoint) else {
            return NSNotFound
        }
        return characterIndex(at: localPoint) ?? NSNotFound
    }

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == .string || returnType == .string {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }
}

private extension TextInputView {
    /// The part of `range` that falls inside the buffer. An over-long proposed range is clamped
    /// instead of rejected, which is what `NSTextInputClient` asks for.
    func clampedTextRange(_ range: NSRange) -> NSRange {
        let length = stringView.length
        guard range.location < length else {
            return NSRange(location: length, length: 0)
        }
        let location = max(range.location, 0)
        let end = min(location + max(range.length, 0), length)
        return NSRange(location: location, length: max(end - location, 0))
    }

    private static func text(from value: Any) -> String {
        if let string = value as? String {
            return string
        } else if let attributedString = value as? NSAttributedString {
            return attributedString.string
        } else if let attributedString = value as? NSMutableAttributedString {
            return attributedString.string
        } else {
            return "\(value)"
        }
    }

    private func applyReplacementRange(_ replacementRange: NSRange) {
        // While composing at several carets the marked ranges say where the text goes.
        guard replacementRange.location != NSNotFound, multiCaretMarkedRanges == nil else {
            return
        }
        guard isMultiCursorActive, let primary = selection else {
            selection = replacementRange
            return
        }
        // The input method knows the primary caret only. What it replaces there (the letter before the caret,
        // when an accent is picked from the press-and-hold menu) is replaced the same way at every caret.
        let offset = replacementRange.location - primary.location
        let ranges = selectedRanges.map { NSRange(location: $0.location + offset, length: replacementRange.length) }
        guard ranges.allSatisfy({ $0.location >= 0 && $0.upperBound <= stringView.length }),
              MultiSelectionController.normalize(ranges) == ranges else {
            selection = replacementRange
            return
        }
        applySelectedRanges(ranges, primaryIndex: multiSelectionController.primaryIndex)
    }
}
