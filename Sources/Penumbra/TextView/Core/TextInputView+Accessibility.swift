@preconcurrency import AppKit

/// The editor as an accessible text area, the role `NSTextView` has: VoiceOver and other assistive
/// apps read its text, follow and set the selection, move by line, and find a range's frame or the
/// character under a point. Lookups are by line row (`LineManager`), not by copying the document;
/// only `accessibilityValue` returns the whole text, which is what an assistive app asks for when it
/// wants it, never on a keystroke.
extension TextInputView {
    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .textArea
    }

    override func accessibilityRoleDescription() -> String? {
        NSAccessibility.Role.textArea.description(with: nil)
    }

    override func accessibilityLabel() -> String? {
        accessibilityEditorLabel ?? "Editor"
    }

    override func isAccessibilityFocused() -> Bool {
        window?.firstResponder === self
    }

    override func isAccessibilityEnabled() -> Bool {
        true
    }

    override func accessibilityValue() -> Any? {
        stringView.string as String
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        guard delegate?.textInputViewIsEditable(self) ?? true, let text = accessibilityValue as? String else { return }
        replaceAsOneUndoStep(NSRange(location: 0, length: stringView.length), with: text)
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(setAccessibilityValue(_:)) || selector == #selector(setAccessibilitySelectedText(_:)) {
            return delegate?.textInputViewIsEditable(self) ?? true
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityNumberOfCharacters() -> Int {
        stringView.length
    }

    override func accessibilitySelectedText() -> String? {
        guard let selection, selection.length > 0 else { return "" }
        return stringView.substring(in: selection) ?? ""
    }

    override func setAccessibilitySelectedText(_ accessibilitySelectedText: String?) {
        guard delegate?.textInputViewIsEditable(self) ?? true, let selection else { return }
        replaceAsOneUndoStep(selection, with: accessibilitySelectedText ?? "")
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        selection ?? NSRange(location: stringView.length, length: 0)
    }

    override func setAccessibilitySelectedTextRange(_ accessibilitySelectedTextRange: NSRange) {
        selection = clampedAccessibilityRange(accessibilitySelectedTextRange)
    }

    override func accessibilitySelectedTextRanges() -> [NSValue]? {
        selectedRanges.map { NSValue(range: $0) }
    }

    override func setAccessibilitySelectedTextRanges(_ accessibilitySelectedTextRanges: [NSValue]?) {
        let ranges = (accessibilitySelectedTextRanges ?? []).map { clampedAccessibilityRange($0.rangeValue) }
        guard !ranges.isEmpty else { return }
        selectedRanges = ranges
    }

    override func accessibilityInsertionPointLineNumber() -> Int {
        let location = selection?.location ?? 0
        return lineManager.row(containingCharacterAt: min(location, stringView.length)) ?? 0
    }

    override func accessibilityLine(for index: Int) -> Int {
        lineManager.row(containingCharacterAt: min(max(index, 0), stringView.length)) ?? 0
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        guard line >= 0, line < lineManager.lineCount else { return NSRange(location: NSNotFound, length: 0) }
        let info = lineManager.lineInfo(atRow: line)
        return NSRange(location: info.location, length: info.totalLength)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        stringView.substring(in: clampedAccessibilityRange(range))
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        accessibilityString(for: range).map { NSAttributedString(string: $0) }
    }

    override func accessibilityRange(for index: Int) -> NSRange {
        guard index >= 0, index < stringView.length else { return NSRange(location: NSNotFound, length: 0) }
        return stringView.rangeOfComposedCharacterSequence(at: index)
    }

    override func accessibilityStyleRange(for index: Int) -> NSRange {
        // Text is not described by style runs; a line is the unit assistive apps step through.
        accessibilityRange(forLine: accessibilityLine(for: index))
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        let visible = visibleRect
        guard let first = characterIndex(at: CGPoint(x: visible.minX, y: visible.minY)),
              let last = characterIndex(at: CGPoint(x: visible.maxX, y: visible.maxY)) else {
            return NSRange(location: 0, length: stringView.length)
        }
        let lower = min(first, last)
        return NSRange(location: lower, length: max(first, last) - lower)
    }

    /// Screen frame of the first line of `range`, like `NSTextView`.
    override func accessibilityFrame(for range: NSRange) -> NSRect {
        firstRect(forCharacterRange: clampedAccessibilityRange(range), actualRange: nil)
    }

    /// The character under a point in screen coordinates.
    override func accessibilityRange(for point: NSPoint) -> NSRange {
        guard let window else { return NSRange(location: NSNotFound, length: 0) }
        let windowPoint = window.convertPoint(fromScreen: point)
        let local = convert(windowPoint, from: nil)
        guard let index = characterIndex(at: local) else { return NSRange(location: NSNotFound, length: 0) }
        return accessibilityRange(for: min(index, max(0, stringView.length - 1)))
    }

    /// An edit an assistive app makes is its own undo step, never merged with typing around it.
    private func replaceAsOneUndoStep(_ range: NSRange, with text: String) {
        timedUndoManager.beginIsolatedUndoGrouping()
        replace(IndexedRange(range), withText: text)
        timedUndoManager.endUndoGrouping()
    }

    private func clampedAccessibilityRange(_ range: NSRange) -> NSRange {
        let length = stringView.length
        let location = min(max(range.location == NSNotFound ? length : range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    /// Tells assistive apps the text changed. Cheap: a notification, no text is read.
    func postAccessibilityValueChanged() {
        accessibilityValueChangedPosts &+= 1
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    /// Tells assistive apps the selection moved.
    func postAccessibilitySelectionChanged() {
        accessibilitySelectionChangedPosts &+= 1
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }
}
