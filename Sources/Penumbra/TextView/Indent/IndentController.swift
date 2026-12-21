import Foundation
@preconcurrency import AppKit

@MainActor
protocol IndentControllerDelegate: AnyObject {
    func indentController(_ controller: IndentController, shouldInsert text: String, in range: NSRange)
    func indentController(_ controller: IndentController, shouldSelect range: NSRange)
    func indentControllerDidUpdateTabWidth(_ controller: IndentController)
}

@MainActor
final class IndentController {
    weak var delegate: IndentControllerDelegate?
    /// Host handlers consulted before the built-in Enter handlers.
    var enterHandlerDelegates: [EnterHandlerDelegate] = []
    /// Whether Enter after an unmatched `{` also inserts the `}`.
    var insertsClosingBraceOnEnter = false
    var continuesLineCommentsOnEnter = false
    var continuesMarkdownListsOnEnter = false
    var stringView: StringView
    var lineManager: LineManager
    var languageMode: InternalLanguageMode
    var indentFont: NSFont {
        didSet {
            if indentFont != oldValue {
                _tabWidth = nil
            }
        }
    }
    var indentStrategy: IndentStrategy {
        didSet {
            if indentStrategy != oldValue {
                _tabWidth = nil
            }
        }
    }
    var tabWidth: CGFloat {
        if let tabWidth = _tabWidth {
            return tabWidth
        } else {
            let tabWidth = TabWidthMeasurer.tabWidth(tabLength: indentStrategy.tabLength, font: indentFont)
            if tabWidth != _tabWidth {
                _tabWidth = tabWidth
                delegate?.indentControllerDidUpdateTabWidth(self)
            }
            return tabWidth
        }
    }

    private var _tabWidth: CGFloat?

    init(stringView: StringView, lineManager: LineManager, languageMode: InternalLanguageMode, indentStrategy: IndentStrategy, indentFont: NSFont) {
        self.stringView = stringView
        self.lineManager = lineManager
        self.languageMode = languageMode
        self.indentStrategy = indentStrategy
        self.indentFont = indentFont
    }

    func shiftLeft(in selectedRange: NSRange) {
        let lines = lineManager.lines(in: selectedRange)
        let originalRange = range(surrounding: lines)
        var newSelectedRange = selectedRange
        var replacementString: String?
        let indentString = indentStrategy.string(indentLevel: 1)
        let utf8IndentLength = indentString.count
        let utf16IndentLength = indentString.utf16.count
        for (lineIndex, line) in lines.enumerated() {
            let lineRange = NSRange(location: line.location, length: line.data.totalLength)
            let lineString = stringView.substring(in: lineRange) ?? ""
            // A full indent unit comes off; a line indented by less (or by the other kind of whitespace) loses what is
            // there, up to one unit, as IntelliJ's Unindent does.
            let removed: Int
            if lineString.hasPrefix(indentString) {
                removed = utf8IndentLength
            } else if lineString.hasPrefix("\t") {
                removed = 1
            } else {
                removed = min(lineString.prefix { $0 == " " }.count, indentStrategy.tabLength)
            }
            guard removed > 0 else {
                replacementString = (replacementString ?? "") + lineString
                continue
            }
            let utf16Removed = removed == utf8IndentLength ? utf16IndentLength : removed
            let startIndex = lineString.index(lineString.startIndex, offsetBy: removed)
            let endIndex = lineString.endIndex
            replacementString = (replacementString ?? "") + lineString[startIndex ..< endIndex]
            if lineIndex == 0 {
                // We don't want the selection to move to the previous line when we can't shift left anymore.
                // Therefore we keep it to the minimum location, which is the location the line starts on.
                // If we try to exceed that, we need to adjust the length of the selected range.
                let preferredLocation = newSelectedRange.location - utf16Removed
                let newLocation = max(preferredLocation, originalRange.location)
                newSelectedRange.location = newLocation
                if newLocation > preferredLocation {
                    let preferredLength = newSelectedRange.length - (newLocation - preferredLocation)
                    newSelectedRange.length = max(preferredLength, 0)
                }
            } else {
                newSelectedRange.length -= utf16Removed
            }
        }
        if let replacementString = replacementString {
            delegate?.indentController(self, shouldInsert: replacementString, in: originalRange)
            delegate?.indentController(self, shouldSelect: newSelectedRange)
        }
    }

    func shiftRight(in selectedRange: NSRange) {
        let lines = lineManager.lines(in: selectedRange)
        let originalRange = range(surrounding: lines)
        var newSelectedRange = selectedRange
        var replacementString: String?
        let indentString = indentStrategy.string(indentLevel: 1)
        let indentLength = indentString.utf16.count
        for (lineIndex, line) in lines.enumerated() {
            let lineRange = NSRange(location: line.location, length: line.data.totalLength)
            let lineString = stringView.substring(in: lineRange) ?? ""
            replacementString = (replacementString ?? "") + indentString + lineString
            if lineIndex == 0 {
                newSelectedRange.location += indentLength
            } else {
                newSelectedRange.length += indentLength
            }
        }
        if let replacementString = replacementString {
            delegate?.indentController(self, shouldInsert: replacementString, in: originalRange)
            delegate?.indentController(self, shouldSelect: newSelectedRange)
        }
    }

    /// Set while Enter runs at several carets, last one first; see ``EnterScanCache``.
    var enterScanCache: EnterScanCache?

    func insertLineBreak(in range: NSRange, using lineEnding: LineEnding) {
        var controller = EnterController(stringView: stringView,
                                         lineManager: lineManager,
                                         languageMode: languageMode,
                                         indentStrategy: indentStrategy,
                                         hostDelegates: enterHandlerDelegates)
        controller.scanCache = enterScanCache
        controller.insertsClosingBrace = insertsClosingBraceOnEnter
        controller.continuesLineComments = continuesLineCommentsOnEnter
        controller.continuesMarkdownLists = continuesMarkdownListsOnEnter
        guard let edit = controller.makeEdit(in: range, lineEnding: lineEnding) else {
            delegate?.indentController(self, shouldInsert: lineEnding.symbol, in: range)
            return
        }
        delegate?.indentController(self, shouldInsert: edit.text, in: edit.replacementRange)
        if let caretOffset = edit.caretOffset, caretOffset != edit.text.utf16.count {
            let caret = NSRange(location: edit.replacementRange.location + caretOffset, length: 0)
            delegate?.indentController(self, shouldSelect: caret)
        }
    }

    // Returns the range of an indentation text if the cursor is placed after an indentation.
    // This can be used when doing a deleteBackward operation to delete an indent level.
    func indentRangeInFrontOfLocation(_ location: Int) -> NSRange? {
        guard let line = lineManager.line(containingCharacterAt: location) else {
            return nil
        }
        let tabLength: Int
        switch indentStrategy {
        case .tab:
            tabLength = 1
        case .space(let length):
            tabLength = length
        }
        let localLocation = location - line.location
        guard localLocation >= tabLength else {
            return nil
        }
        let indentLevel = languageMode.currentIndentLevel(of: line, using: indentStrategy)
        let indentString = indentStrategy.string(indentLevel: indentLevel)
        guard localLocation <= indentString.utf16.count else {
            return nil
        }
        guard localLocation % tabLength == 0 else {
            return nil
        }
        return NSRange(location: location - tabLength, length: tabLength)
    }
}

extension IndentController {
    private func range(surrounding lines: [DocumentLineNode]) -> NSRange {
        let firstLine = lines[0]
        let lastLine = lines[lines.count - 1]
        let location = firstLine.location
        let length = (lastLine.location - location) + lastLine.data.totalLength
        return NSRange(location: location, length: length)
    }
}
