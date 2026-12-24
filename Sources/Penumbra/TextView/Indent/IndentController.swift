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

    /// Adds one level of indentation to the line at `row`.
    func indentEdit(atRow row: Int) -> TextInputView.LineEdit? {
        TextInputView.LineEdit(range: NSRange(location: lineManager.location(ofRow: row), length: 0),
                               text: indentStrategy.string(indentLevel: 1))
    }

    /// Removes one level of indentation from the line at `row`. A line indented by less (or by the other kind
    /// of whitespace) loses what is there, up to one unit, as IntelliJ's Unindent does.
    func outdentEdit(atRow row: Int) -> TextInputView.LineEdit? {
        let line = lineManager.lineInfo(atRow: row)
        let indentString = indentStrategy.string(indentLevel: 1)
        let prefixLength = min(line.length, max(indentString.utf16.count, indentStrategy.tabLength))
        let prefix = stringView.substring(in: NSRange(location: line.location, length: prefixLength)) ?? ""
        let removed: Int
        if prefix.hasPrefix(indentString) {
            removed = indentString.utf16.count
        } else if prefix.hasPrefix("\t") {
            removed = 1
        } else {
            removed = min(prefix.prefix { $0 == " " }.count, indentStrategy.tabLength)
        }
        guard removed > 0 else {
            return nil
        }
        return TextInputView.LineEdit(range: NSRange(location: line.location, length: removed), text: "")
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
}
