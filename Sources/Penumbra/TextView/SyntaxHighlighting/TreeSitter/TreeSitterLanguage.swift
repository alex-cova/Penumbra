import Foundation
import os
import TreeSitter

private let treeSitterQueryLog = Logger(subsystem: "Penumbra", category: "TreeSitterQuery")

/// Language to use for syntax highlighting with Tree-sitter.
///
/// Use a `TreeSitterLanguage` with ``TreeSitterLanguageMode`` to perform syntax highlighting using [Tree-sitter](https://tree-sitter.github.io/tree-sitter/).
///
/// Refer to <doc:AddingATreeSitterLanguage> for more information on adding a Tree-sitter language to your project.
public final class TreeSitterLanguage {
    /// Reference to the raw Tree-sitter language.
    public let languagePointer: TreeSitterLanguagePointer
    /// Query used for syntax highlighting.
    public let highlightsQuery: TreeSitterLanguage.Query?
    /// Query used for detecting injected languages.
    public let injectionsQuery: TreeSitterLanguage.Query?
    /// Rules used for indenting text.
    public let indentationScopes: TreeSitterIndentationScopes?
    /// The token that starts a line comment (e.g. `"//"`, `"#"`), or `nil` if this language has no
    /// line-comment syntax. Drives ``TextView/toggleComment()``.
    public let lineCommentPrefix: String?
    /// The tokens that open and close a block comment (e.g. `/*` and `*/`), or `nil` if this
    /// language has none. Drives ``TextView/toggleBlockComment()``.
    public let blockCommentDelimiters: BlockCommentDelimiters?
    /// Rules for the Enter key (block-comment continuation, string splitting, structure-aware indent),
    /// or `nil` for the generic behavior. See ``EnterBehavior``.
    public let enterBehavior: EnterBehavior?
    /// Whether a line that starts with one to six `#`s and a space is an ATX heading (Markdown).
    /// While a parse is pending after an edit, the editor then draws such a line in its heading
    /// font and color instead of the body font. Leave it `false` for languages where `#` starts a
    /// comment: a `# comment` must never be scaled. Set it before the language is first used.
    public var predictsATXHeadings = false

    var internalLanguage: TreeSitterInternalLanguage {
        prepare()
        if let _internalLanguage = _internalLanguage {
            return _internalLanguage
        } else {
            fatalError("Cannot get internal representation of Tree-sitter language")
        }
    }

    private var isPrepared = false
    private var _internalLanguage: TreeSitterInternalLanguage?

    /// Creates a language to be used with `TreeSitterLanguageMode`.
    /// - Parameters:
    ///   - language: Reference to the raw Tree-sitter language.
    ///   - highlightsQuery: Query used for syntax highlighting.
    ///   - injectionsQuery: Query used for detecting injected languages.
    ///   - indentationScopes: Rules used for indenting text.
    ///   - lineCommentPrefix: The token that starts a line comment (e.g. `"//"`), or `nil` if this
    ///     language has no line-comment syntax.
    ///   - blockCommentDelimiters: The tokens around a block comment, or `nil` if there is no such syntax.
    ///   - enterBehavior: Language-specific Enter-key rules, or `nil`.
    public init(_ language: TreeSitterLanguagePointer,
                highlightsQuery: TreeSitterLanguage.Query? = nil,
                injectionsQuery: TreeSitterLanguage.Query? = nil,
                indentationScopes: TreeSitterIndentationScopes? = nil,
                lineCommentPrefix: String? = nil,
                blockCommentDelimiters: BlockCommentDelimiters? = nil,
                enterBehavior: EnterBehavior? = nil) {
        self.languagePointer = language
        self.highlightsQuery = highlightsQuery
        self.injectionsQuery = injectionsQuery
        self.indentationScopes = indentationScopes
        self.lineCommentPrefix = lineCommentPrefix
        self.blockCommentDelimiters = blockCommentDelimiters
        self.enterBehavior = enterBehavior
    }

    public convenience init<T>(_ language: UnsafePointer<T>,
                highlightsQuery: TreeSitterLanguage.Query? = nil,
                injectionsQuery: TreeSitterLanguage.Query? = nil,
                indentationScopes: TreeSitterIndentationScopes? = nil,
                lineCommentPrefix: String? = nil,
                blockCommentDelimiters: BlockCommentDelimiters? = nil,
                enterBehavior: EnterBehavior? = nil) {
        self.init(TreeSitterLanguagePointer(language),
                  highlightsQuery: highlightsQuery,
                  injectionsQuery: injectionsQuery,
                  indentationScopes: indentationScopes,
                  lineCommentPrefix: lineCommentPrefix,
                  blockCommentDelimiters: blockCommentDelimiters,
                  enterBehavior: enterBehavior)
    }

    /// Prepares the language to be used by Penumbra. This can be called on a background queue to have the language prepared before it is needed.
    ///
    /// If the language haven't been explicitly prepared, Penumbra will automatically do it before it's used.
    public func prepare() {
        if !isPrepared {
            _internalLanguage = TreeSitterInternalLanguage(self)
            isPrepared = true
        }
    }
}

extension TreeSitterLanguage {
    /// A query that does not compile against the language it is for.
    public struct InvalidQuery: Error, Sendable, CustomStringConvertible {
        public let description: String
    }

    /// A copy of this language that uses the given queries in place of its own; `nil` keeps the
    /// query it has. For queries that come from outside the app, such as a user's override file.
    /// - Throws: ``InvalidQuery`` when a given query does not compile.
    public func replacingQueries(highlights: Query? = nil, injections: Query? = nil) throws -> TreeSitterLanguage {
        for query in [highlights, injections] {
            guard let source = query?.string else { continue }
            do {
                _ = try TreeSitterQuery(source: source, language: languagePointer)
            } catch {
                throw InvalidQuery(description: String(describing: error))
            }
        }
        let language = TreeSitterLanguage(languagePointer,
                                          highlightsQuery: highlights ?? highlightsQuery,
                                          injectionsQuery: injections ?? injectionsQuery,
                                          indentationScopes: indentationScopes,
                                          lineCommentPrefix: lineCommentPrefix,
                                          blockCommentDelimiters: blockCommentDelimiters,
                                          enterBehavior: enterBehavior)
        language.predictsATXHeadings = predictsATXHeadings
        return language
    }

    /// The highlights query's source, for tests of where a query came from.
    @_spi(Testing) public var highlightsQueryTextForTesting: String? { highlightsQuery?.string }

    /// Combines the contents of several query files into a single query.
    ///
    /// Files that cannot be read are skipped. Returns `nil` when every file is missing
    /// or empty, so callers can fall back to no query for that slot.
    /// - Parameter fileURLs: URLs of the query files to concatenate, in order.
    public static func combinedQuery(fromFilesAt fileURLs: [URL]) -> Query? {
        let rawQuery = fileURLs.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        return rawQuery.isEmpty ? nil : Query(string: rawQuery)
    }

    /// A set of patterns to be matched against the syntax tree. Queries are used for syntax highlighting and detecting injected languages.
    ///
    /// Please refer to Tree-sitter's documentation for more information on queries:
    /// https://tree-sitter.github.io/tree-sitter/using-parsers#pattern-matching-with-queries
    public final class Query {
        let string: String?

        /// Creates a query with the contents of a provided file, or `nil` when the file
        /// cannot be read. Callers degrade to no query for that slot — never a crash.
        ///
        /// The file at the specified URL is read synchronously when the initializer is called.
        /// - Parameters:
        ///   - fileURL: URL of file to load contents from.
        public init?(contentsOf fileURL: URL) {
            guard let string = try? String(contentsOf: fileURL, encoding: .utf8) else {
                return nil
            }
            self.string = string
        }

        /// Creates a query with the specified string.
        /// - Parameters:
        ///   - string: Raw representation of the query.
        public init(string: String) {
            self.string = string
        }
    }
}

private extension TreeSitterInternalLanguage {
    // The initializer is kept in an extension in this file to avoid accidentally using it throughout the codebase
    // instead of using the `internalLanguage` property on TreeSitterLanguage.
    convenience init(_ language: TreeSitterLanguage) {
        let highlightsQuery = Self.makeInternalQuery(from: language.highlightsQuery, with: language.languagePointer)
        let injectionsQuery = Self.makeInternalQuery(from: language.injectionsQuery, with: language.languagePointer)
        self.init(languagePointer: language.languagePointer,
                  highlightsQuery: highlightsQuery,
                  injectionsQuery: injectionsQuery,
                  indentationScopes: language.indentationScopes,
                  lineCommentPrefix: language.lineCommentPrefix,
                  blockCommentDelimiters: language.blockCommentDelimiters,
                  enterBehavior: language.enterBehavior)
        predictsATXHeadings = language.predictsATXHeadings
    }

    /// An invalid query disables highlighting for that slot — never a crash, never silent.
    /// The failure is logged in all builds so a broken bundled query is diagnosable from Console.
    private static func makeInternalQuery(from query: TreeSitterLanguage.Query?, with language: TreeSitterLanguagePointer) -> TreeSitterQuery? {
        if let string = query?.string {
            do {
                return try TreeSitterQuery(source: string, language: language)
            } catch {
                treeSitterQueryLog.error("Invalid TreeSitterLanguage.Query (\(error, privacy: .public)). Highlighting for that slot is disabled.")
                return nil
            }
        } else {
            return nil
        }
    }
}
