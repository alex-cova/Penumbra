import Foundation

/// A variable of a structural pattern, `$name$` in the pattern text, and what it may bind to.
public struct JavaStructuralVariable: Sendable, Equatable, Codable {
    public var name: String
    /// How many items of a list (arguments, statements, parameters) the variable stands for. The default, exactly
    /// one, makes it match one expression, name or type; `0...nil` makes `$args$` match any number of arguments.
    public var minCount: Int
    /// `nil` for no upper bound.
    public var maxCount: Int?
    /// A regular expression the whole text of the bound code must match (or must not, see ``negatesTextPattern``).
    public var textPattern: String?
    public var negatesTextPattern: Bool

    public init(name: String, minCount: Int = 1, maxCount: Int? = 1, textPattern: String? = nil, negatesTextPattern: Bool = false) {
        self.name = name
        self.minCount = minCount
        self.maxCount = maxCount
        self.textPattern = textPattern
        self.negatesTextPattern = negatesTextPattern
    }

    var hasDefaultCount: Bool { minCount == 1 && maxCount == 1 }
}

/// A structural search (and, with ``replacement``, replace): Java code with `$name$` placeholders, and what each
/// placeholder may match.
public struct JavaStructuralQuery: Sendable, Equatable {
    public var pattern: String
    /// Java with the same placeholders, written in place of every match. `nil` for a search.
    public var replacement: String?
    public var variables: [JavaStructuralVariable]

    public init(pattern: String, replacement: String? = nil, variables: [JavaStructuralVariable] = []) {
        self.pattern = pattern
        self.replacement = replacement
        self.variables = variables
    }

    func variable(_ name: String) -> JavaStructuralVariable {
        variables.first { $0.name == name } ?? JavaStructuralVariable(name: name)
    }
}

/// One place a pattern matched.
public struct JavaStructuralMatch: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let url: URL
    /// UTF-8 byte range of the matched code in the file.
    public let byteRange: Range<Int>
    public let utf16Range: NSRange
    /// The matched code as it was read, so a replacement can tell the file changed since.
    public let matchedText: String
    /// Zero-based line and UTF-16 column of the start.
    public let line: Int
    public let column: Int
    public let lineText: String
    /// The code each variable bound to (empty for a list that matched nothing).
    public let bindings: [String: String]

    init(
        url: URL, byteRange: Range<Int>, utf16Range: NSRange, matchedText: String, line: Int, column: Int, lineText: String,
        bindings: [String: String]
    ) {
        id = UUID()
        self.url = url
        self.byteRange = byteRange
        self.utf16Range = utf16Range
        self.matchedText = matchedText
        self.line = line
        self.column = column
        self.lineText = lineText
        self.bindings = bindings
    }
}

/// What the pattern analysis found out about a pattern's text.
public struct JavaStructuralPatternInfo: Sendable, Equatable {
    /// The variables in order of appearance.
    public let variables: [String]
    /// How the pattern reads: an expression, statements, class members, a type declaration or a type.
    public let kind: String
}

public enum JavaStructuralError: Error, Equatable, LocalizedError {
    case emptyPattern
    case invalidPattern(String)
    case invalidRegularExpression(variable: String)
    case invalidReplacement(String)
    case unsupportedReplacement(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPattern: return "Enter a pattern."
        case .invalidPattern(let reason): return reason
        case .invalidRegularExpression(let name): return "The text pattern of $\(name)$ is not a valid regular expression."
        case .invalidReplacement(let reason): return reason
        case .unsupportedReplacement(let reason): return reason
        }
    }
}
