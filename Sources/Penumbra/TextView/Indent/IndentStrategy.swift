import EditorIntelligence
import Foundation

/// Strategy to use when indenting text.
public enum IndentStrategy: Equatable {
    /// Indent using tabs. The specified length is used to determine the width of the tab measured in space characers.
    case tab(length: Int)
    /// Indent using a number of spaces.
    case space(length: Int)
}

extension IndentStrategy {
    /// What a language server's formatting request should be told.
    var formattingStyle: DocumentFormattingStyle {
        switch self {
        case .tab(let length):
            return DocumentFormattingStyle(tabSize: length, insertSpaces: false)
        case .space(let length):
            return DocumentFormattingStyle(tabSize: length, insertSpaces: true)
        }
    }

    var tabLength: Int {
        switch self {
        case .tab(let length):
            return length
        case .space(let length):
            return length
        }
    }

    func string(indentLevel: Int) -> String {
        switch self {
        case .tab:
            return String(repeating: Symbol.Character.tab, count: indentLevel)
        case .space(let length):
            return String(repeating: Symbol.Character.space, count: length * indentLevel)
        }
    }
}
