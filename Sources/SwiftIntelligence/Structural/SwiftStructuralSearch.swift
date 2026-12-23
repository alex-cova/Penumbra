import EditorIntelligence
import Foundation
import SwiftOperators
import SwiftParser
import SwiftSyntax

/// What one `$name$` of a pattern may match.
public struct SwiftStructuralVariable: Sendable, Equatable {
    public var name: String
    public var minCount: Int
    /// nil is no limit.
    public var maxCount: Int?
    public var textPattern: String?
    public var negatesTextPattern: Bool

    public init(name: String, minCount: Int = 1, maxCount: Int? = 1, textPattern: String? = nil, negatesTextPattern: Bool = false) {
        self.name = name
        self.minCount = minCount
        self.maxCount = maxCount
        self.textPattern = textPattern
        self.negatesTextPattern = negatesTextPattern
    }
}

public struct SwiftStructuralQuery: Sendable, Equatable {
    public var pattern: String
    public var replacement: String?
    public var variables: [SwiftStructuralVariable]

    public init(pattern: String, replacement: String? = nil, variables: [SwiftStructuralVariable] = []) {
        self.pattern = pattern
        self.replacement = replacement
        self.variables = variables
    }
}

public struct SwiftStructuralMatch: Sendable, Equatable {
    public let url: URL
    public let byteRange: Range<Int>
    public let utf16Range: NSRange
    public let matchedText: String
    public let line: Int
    public let column: Int
    public let lineText: String
    public let bindings: [String: String]
    /// Variables bound to an operator expression, which a replacement may have to parenthesize.
    let compound: Set<String>
}

public struct SwiftStructuralError: Error, LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// Structural search and replace over Swift: a pattern is Swift with `$name$` placeholders, matched
/// against syntax trees, so spacing, line breaks and comments do not matter.
///
/// It knows no types. Declarations may have attributes and modifiers the pattern does not mention, and
/// a type declared with `{}` in the pattern matches whatever its members are.
public enum SwiftStructuralSearch {
    public struct Result: Sendable {
        public var matches: [SwiftStructuralMatch]
        public var filesSearched: Int
        public var isTruncated: Bool
    }

    public struct PatternInfo: Sendable, Equatable {
        public var variables: [String]
        public var kind: String
    }

    public static func analyze(_ pattern: String) throws -> PatternInfo {
        let parsed = try Pattern(pattern)
        return PatternInfo(variables: parsed.variables, kind: parsed.kind)
    }

    // MARK: - Search

    public static func matches(of query: SwiftStructuralQuery, in source: String, url: URL) throws -> [SwiftStructuralMatch] {
        matches(try Pattern(query.pattern), variables: try constraints(query), source: source, url: url)
    }

    public static func search(
        _ query: SwiftStructuralQuery, in files: [URL], textProvider: (@Sendable (URL) async -> String?)? = nil, limit: Int = 5000
    ) async throws -> Result {
        // Fail on a bad pattern once, before any file is read.
        let required = try Pattern(query.pattern).requiredWords
        _ = try constraints(query)
        var result = Result(matches: [], filesSearched: 0, isTruncated: false)
        let width = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
        var iterator = files.makeIterator()
        try await withThrowingTaskGroup(of: (Int, [SwiftStructuralMatch]).self) { group in
            func addNext() -> Bool {
                guard let url = iterator.next() else { return false }
                group.addTask {
                    guard !Task.isCancelled else { return (0, []) }
                    var text: String?
                    if let textProvider { text = await textProvider(url) }
                    if text == nil { text = try? String(contentsOf: url, encoding: .utf8) }
                    guard let text else { return (0, []) }
                    guard required.allSatisfy({ text.contains($0) }) else { return (1, []) }
                    return (1, matches(try Pattern(query.pattern), variables: try constraints(query), source: text, url: url))
                }
                return true
            }
            for _ in 0..<width where !addNext() { break }
            while let (searched, found) = try await group.next() {
                result.filesSearched += searched
                result.matches += found
                if result.matches.count >= limit {
                    result.isTruncated = true
                    group.cancelAll()
                    continue
                }
                if !Task.isCancelled { _ = addNext() }
            }
        }
        result.matches.sort {
            $0.url.path != $1.url.path ? $0.url.path < $1.url.path : $0.byteRange.lowerBound < $1.byteRange.lowerBound
        }
        if result.matches.count > limit { result.matches = Array(result.matches.prefix(limit)) }
        return result
    }

    private static func constraints(_ query: SwiftStructuralQuery) throws -> [String: Constraint] {
        var result: [String: Constraint] = [:]
        for variable in query.variables {
            var regex: NSRegularExpression?
            if let text = variable.textPattern, !text.isEmpty {
                do { regex = try NSRegularExpression(pattern: text) } catch {
                    throw SwiftStructuralError("$\(variable.name)$: the text is not a valid regular expression.")
                }
            }
            result[variable.name] = Constraint(variable: variable, regex: regex)
        }
        return result
    }

    private static func matches(
        _ pattern: Pattern, variables: [String: Constraint], source: String, url: URL
    ) -> [SwiftStructuralMatch] {
        let tree = folded(Parser.parse(source: source))
        let matcher = Matcher(variables: variables)
        var found: [(range: Range<Int>, bindings: Bindings)] = []

        func visit(_ node: Syntax) {
            for root in pattern.nodes {
                var bindings = Bindings()
                if matcher.matches(root, node, &bindings) { found.append((trimmed(node), bindings)) }
            }
            // A run of statements or declarations matches a stretch of a block.
            if pattern.run.count > 1 {
                let elements: [Syntax]? = node.as(CodeBlockItemListSyntax.self)?.map { Syntax($0) }
                    ?? node.as(MemberBlockItemListSyntax.self)?.map { Syntax($0) }
                if let elements {
                    var start = 0
                    while start < elements.count {
                        var bindings = Bindings()
                        if let length = matcher.matchPrefix(pattern.run[...], elements[start...], &bindings), length > 0 {
                            let last = elements[start + length - 1]
                            found.append((trimmed(elements[start]).lowerBound..<trimmed(last).upperBound, bindings))
                            start += length
                        } else {
                            start += 1
                        }
                    }
                }
            }
            for child in node.children(viewMode: .sourceAccurate) { visit(child) }
        }
        visit(Syntax(tree))

        guard !found.isEmpty else { return [] }
        let map = SourceTextMap(source)
        var seen = Set<Range<Int>>()
        return found.filter { seen.insert($0.range).inserted }.sorted { $0.range.lowerBound < $1.range.lowerBound }.map {
            let range = map.range(bytes: $0.range)
            return SwiftStructuralMatch(
                url: url, byteRange: $0.range,
                utf16Range: NSRange(location: range.start.utf16Offset, length: range.end.utf16Offset - range.start.utf16Offset),
                matchedText: map.text(bytes: $0.range), line: range.start.line, column: range.start.column,
                lineText: map.lineContents(containingUTF16: range.start.utf16Offset).text,
                bindings: $0.bindings.values, compound: $0.bindings.compound
            )
        }
    }

    // MARK: - Replace

    public static func validateReplacement(of query: SwiftStructuralQuery) throws {
        guard let replacement = query.replacement else { return }
        let pattern = try Pattern(query.pattern)
        let parsed: Pattern
        do { parsed = try Pattern(replacement) } catch {
            throw SwiftStructuralError("The replacement is not valid Swift.")
        }
        let unknown = parsed.variables.filter { !pattern.variables.contains($0) }
        if !unknown.isEmpty {
            throw SwiftStructuralError("\(unknown.map { "$\($0)$" }.joined(separator: ", ")) is not in the pattern.")
        }
    }

    /// The edit that writes the replacement over each match. Matches inside another are left to the outer
    /// one, and text that changed since the search is skipped with a warning.
    public static func replacementPlan(
        for matches: [SwiftStructuralMatch], query: SwiftStructuralQuery,
        textProvider: (@Sendable (URL) async -> String?)? = nil
    ) async throws -> WorkspaceEditPlan {
        guard let template = query.replacement else { throw SwiftStructuralError("Enter a replacement.") }
        try validateReplacement(of: query)
        var plan = WorkspaceEditPlan(title: "Structural Replace")
        let byFile = Dictionary(grouping: matches, by: { $0.url.standardizedFileURL })
        for url in byFile.keys.sorted(by: { $0.path < $1.path }) {
            var text: String?
            if let textProvider { text = await textProvider(url) }
            if text == nil { text = try? String(contentsOf: url, encoding: .utf8) }
            guard let source = text else {
                plan.warnings.append("\(url.lastPathComponent) could not be read.")
                continue
            }
            let bytes = Array(source.utf8)
            let map = SourceTextMap(source)
            var lastEnd = 0
            var skipped = 0
            let ordered = (byFile[url] ?? []).sorted {
                $0.byteRange.lowerBound != $1.byteRange.lowerBound
                    ? $0.byteRange.lowerBound < $1.byteRange.lowerBound : $0.byteRange.upperBound > $1.byteRange.upperBound
            }
            for match in ordered where match.byteRange.lowerBound >= lastEnd {
                guard match.byteRange.upperBound <= bytes.count,
                      String(decoding: bytes[match.byteRange], as: UTF8.self) == match.matchedText else {
                    skipped += 1
                    continue
                }
                var start = match.byteRange.lowerBound
                while start > 0, bytes[start - 1] != 10 { start -= 1 }
                let indent = String(decoding: bytes[start..<match.byteRange.lowerBound].prefix { $0 == 32 || $0 == 9 }, as: UTF8.self)
                let newText = try expand(template, match: match, indent: indent)
                lastEnd = match.byteRange.upperBound
                guard newText != match.matchedText else { continue }
                plan.entries.append(SwiftRefactoringProvider.entry(
                    for: SwiftTextEdit(bytes: match.byteRange, replacement: newText), text: source, map: map, url: url,
                    description: "structural replace", ambiguous: false))
            }
            if skipped > 0 {
                plan.warnings.append("\(url.lastPathComponent): \(skipped) changed since the search and \(skipped == 1 ? "was" : "were") skipped.")
            }
        }
        return plan
    }

    /// `indent` goes on the template's own lines; what a variable matched keeps the layout it had.
    private static func expand(_ template: String, match: SwiftStructuralMatch, indent: String) throws -> String {
        func lines(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: "\n" + indent) }
        let regex = try NSRegularExpression(pattern: #"\$([A-Za-z_][A-Za-z0-9_]*)\$"#)
        let ns = template as NSString
        var out = ""
        var cursor = 0
        for found in regex.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            out += lines(ns.substring(with: NSRange(location: cursor, length: found.range.location - cursor)))
            let name = ns.substring(with: found.range(at: 1))
            guard let bound = match.bindings[name] else { throw SwiftStructuralError("$\(name)$ is not bound by the pattern.") }
            cursor = found.range.location + found.range.length
            // Between delimiters an expression stands by itself; beside an operator or a dot it may not.
            let before = out.last { $0 != " " }
            let after = ns.substring(from: cursor).first { $0 != " " }
            let alone = (before.map { "([{,:=\n".contains($0) } ?? true) && (after.map { ")]},:;\n".contains($0) } ?? true)
            out += match.compound.contains(name) && !alone ? "(\(bound))" : bound
        }
        return out + lines(ns.substring(from: cursor))
    }

    // MARK: - Syntax

    static func folded(_ tree: SourceFileSyntax) -> SourceFileSyntax {
        OperatorTable.standardOperators.foldAll(tree) { _ in }.as(SourceFileSyntax.self) ?? tree
    }

    static func trimmed(_ node: Syntax) -> Range<Int> {
        var end = node.endPositionBeforeTrailingTrivia.utf8Offset
        // A list element's comma separates it from the next; it is not part of it.
        if let comma = node.lastToken(viewMode: .sourceAccurate), comma.tokenKind == .comma {
            end = comma.previousToken(viewMode: .sourceAccurate)?.endPositionBeforeTrailingTrivia.utf8Offset ?? end
        }
        return node.positionAfterSkippingLeadingTrivia.utf8Offset..<end
    }
}

// MARK: - Pattern

private let placeholderPrefix = "__sv_"

private struct Constraint {
    let variable: SwiftStructuralVariable
    let regex: NSRegularExpression?

    func allows(_ text: String) -> Bool {
        guard let regex else { return true }
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let matched = regex.firstMatch(in: text, range: whole).map { $0.range == whole } ?? false
        return matched != variable.negatesTextPattern
    }
}

private struct Pattern {
    /// Single nodes to look for: an expression, a statement, a declaration, a type.
    var nodes: [Syntax] = []
    /// Two or more statements or declarations in a row.
    var run: [Syntax] = []
    var variables: [String] = []
    var kind = ""
    var requiredWords: [String] = []

    init(_ text: String) throws {
        let pattern = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { throw SwiftStructuralError("Enter a pattern.") }
        let placeholder = try NSRegularExpression(pattern: #"\$([A-Za-z_][A-Za-z0-9_]*)\$"#)
        let ns = pattern as NSString
        var seen = Set<String>()
        for match in placeholder.matches(in: pattern, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1))
            if seen.insert(name).inserted { variables.append(name) }
        }
        let source = placeholder.stringByReplacingMatches(
            in: pattern, range: NSRange(location: 0, length: ns.length), withTemplate: placeholderPrefix + "$1")

        func parse(_ source: String) -> SourceFileSyntax? {
            let tree = Parser.parse(source: source)
            return tree.hasError ? nil : SwiftStructuralSearch.folded(tree)
        }
        if let tree = parse(source) {
            let items = Array(tree.statements)
            if items.count == 1 {
                let item = Syntax(items[0].item)
                nodes.append(item)
                kind = items[0].item.is(DeclSyntax.self) ? "declaration" : items[0].item.is(StmtSyntax.self) ? "statement" : "expression"
                // `if` and `switch` are expressions in the tree, wrapped when they stand as statements.
                if let statement = item.as(ExpressionStmtSyntax.self) { nodes = [Syntax(statement.expression)] }
            } else {
                run = items.map { Syntax($0) }
                kind = "statements"
            }
        }
        // The same text may also be a type, which the tree spells differently.
        if let tree = parse("let __sv: \(source)"), tree.statements.count == 1,
           let variable = tree.statements.first?.item.as(VariableDeclSyntax.self), variable.bindings.count == 1,
           let binding = variable.bindings.first, binding.initializer == nil, binding.accessorBlock == nil,
           let type = binding.typeAnnotation?.type, !type.is(IdentifierTypeSyntax.self) || nodes.isEmpty {
            nodes.append(Syntax(type))
            if kind.isEmpty { kind = "type" }
        }
        guard !nodes.isEmpty || !run.isEmpty else {
            throw SwiftStructuralError("This is not Swift that reads as an expression, statements, a declaration or a type.")
        }
        if nodes.count == 1, run.isEmpty, nodes[0].trimmedDescription.hasPrefix(placeholderPrefix),
           variables.count == 1, pattern == "$\(variables[0])$" {
            throw SwiftStructuralError("A pattern that is only a variable matches everything.")
        }
        // Words the pattern spells out: a file without one of them is not even parsed.
        requiredWords = Parser.parse(source: source).tokens(viewMode: .sourceAccurate).compactMap {
            if case .identifier(let word) = $0.tokenKind, !word.hasPrefix(placeholderPrefix) { return word }
            return nil
        }
    }
}

// MARK: - Matching

private struct Bindings {
    var values: [String: String] = [:]
    var compound = Set<String>()
}

private struct Matcher {
    let variables: [String: Constraint]

    private func constraint(_ name: String) -> Constraint {
        variables[name] ?? Constraint(variable: SwiftStructuralVariable(name: name), regex: nil)
    }

    /// The variable `node` stands for, when its whole text is one.
    private func placeholder(_ node: Syntax) -> String? {
        var text = node.trimmedDescription
        if text.hasSuffix(",") { text.removeLast() }
        guard text.hasPrefix(placeholderPrefix) else { return nil }
        let name = text.dropFirst(placeholderPrefix.count)
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } ? String(name) : nil
    }

    private func words(_ text: String) -> [String] {
        Parser.parse(source: text).tokens(viewMode: .sourceAccurate).map(\.text)
    }

    private func bind(_ name: String, _ text: String, compound: Bool, _ bindings: inout Bindings) -> Bool {
        if let known = bindings.values[name] { return words(known) == words(text) }
        guard constraint(name).allows(text) else { return false }
        bindings.values[name] = text
        if compound { bindings.compound.insert(name) }
        return true
    }

    private func text(_ node: Syntax) -> String {
        var text = node.trimmedDescription
        if node.lastToken(viewMode: .sourceAccurate)?.tokenKind == .comma { text.removeLast() }
        return text
    }

    private func isCompound(_ node: Syntax) -> Bool {
        node.is(InfixOperatorExprSyntax.self) || node.is(TernaryExprSyntax.self) || node.is(AsExprSyntax.self)
            || node.is(TryExprSyntax.self) || node.is(AwaitExprSyntax.self) || node.is(PrefixOperatorExprSyntax.self)
    }

    func matches(_ pattern: Syntax, _ node: Syntax, _ bindings: inout Bindings) -> Bool {
        // A placeholder that stands for an expression, a type or a name takes whatever is in its place.
        if let name = placeholder(pattern),
           pattern.is(DeclReferenceExprSyntax.self) || pattern.is(IdentifierTypeSyntax.self)
            || pattern.is(IdentifierPatternSyntax.self) || pattern.is(TokenSyntax.self) {
            let fits: Bool
            if pattern.is(DeclReferenceExprSyntax.self) { fits = node.is(ExprSyntax.self) }
            else if pattern.is(IdentifierTypeSyntax.self) { fits = node.is(TypeSyntax.self) }
            else if pattern.is(IdentifierPatternSyntax.self) { fits = node.is(PatternSyntax.self) }
            else { fits = node.is(TokenSyntax.self) }
            return fits && bind(name, text(node), compound: isCompound(node), &bindings)
        }
        if let token = pattern.as(TokenSyntax.self) {
            return node.as(TokenSyntax.self)?.text == token.text
        }
        guard pattern.kind == node.kind else { return false }
        if pattern.kind.syntaxNodeType is any SyntaxCollection.Type {
            let wanted = Array(pattern.children(viewMode: .sourceAccurate))
            let given = Array(node.children(viewMode: .sourceAccurate))
            // Modifiers and attributes the pattern leaves out do not matter.
            if pattern.is(DeclModifierListSyntax.self) || pattern.is(AttributeListSyntax.self) {
                return wanted.allSatisfy { one in given.contains { words(text($0)) == words(text(one)) } }
            }
            return matchPrefix(wanted[...], given[...], &bindings, all: true) != nil
        }
        // `{}` for the members of a type says nothing about them.
        if let block = pattern.as(MemberBlockSyntax.self), block.members.isEmpty { return true }
        let wanted = significant(pattern)
        let given = significant(node)
        var at = 0
        for child in wanted {
            // Both sides walk the same fixed layout; modifier and attribute lists may be empty on one.
            while at < given.count, !compatible(child, given[at]) {
                guard given[at].is(DeclModifierListSyntax.self) || given[at].is(AttributeListSyntax.self) else { return false }
                at += 1
            }
            guard at < given.count, matches(child, given[at], &bindings) else { return false }
            at += 1
        }
        return given[at...].allSatisfy { $0.is(DeclModifierListSyntax.self) || $0.is(AttributeListSyntax.self) }
    }

    private func compatible(_ pattern: Syntax, _ node: Syntax) -> Bool {
        if pattern.kind == node.kind { return true }
        guard placeholder(pattern) != nil else { return false }
        return (pattern.is(ExprSyntax.self) && node.is(ExprSyntax.self))
            || (pattern.is(TypeSyntax.self) && node.is(TypeSyntax.self))
            || (pattern.is(PatternSyntax.self) && node.is(PatternSyntax.self))
    }

    /// The children without the separators, which depend on what follows and not on the code.
    private func significant(_ node: Syntax) -> [Syntax] {
        node.children(viewMode: .sourceAccurate).filter {
            guard let token = $0.as(TokenSyntax.self) else { return true }
            return token.tokenKind != .comma && token.tokenKind != .semicolon && token.tokenKind != .endOfFile
        }
    }

    /// How many of `nodes` the list `pattern` covers from the start, or nil. A variable with a count
    /// other than exactly one takes that many whole elements.
    func matchPrefix(
        _ pattern: ArraySlice<Syntax>, _ nodes: ArraySlice<Syntax>, _ bindings: inout Bindings, all: Bool = false
    ) -> Int? {
        guard let first = pattern.first else { return all && !nodes.isEmpty ? nil : 0 }
        let rest = pattern.dropFirst()
        let name = placeholder(first)
        // A whole statement or element written as a variable: a statement always, others only with a count.
        let isItem = first.is(CodeBlockItemSyntax.self)
        if let name, isItem || (constraint(name).variable.minCount, constraint(name).variable.maxCount) != (1, 1) {
            let limits = constraint(name).variable
            let most = min(limits.maxCount ?? nodes.count, nodes.count)
            guard limits.minCount <= most else { return nil }
            // The longest run first, so a variable at the end takes all that is left.
            for count in stride(from: most, through: limits.minCount, by: -1) {
                var trial = bindings
                let taken = nodes.prefix(count)
                // The source as it stands, line breaks and comments included.
                var joined = taken.map(\.description).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if joined.hasSuffix(",") { joined.removeLast() }
                if count > 0, !taken.allSatisfy({ constraint(name).allows(text($0)) }) { continue }
                if let known = trial.values[name] {
                    if words(known) != words(joined) { continue }
                } else {
                    trial.values[name] = joined
                }
                if let length = matchPrefix(rest, nodes.dropFirst(count), &trial, all: all) {
                    bindings = trial
                    return count + length
                }
            }
            return nil
        }
        guard let node = nodes.first else { return nil }
        var trial = bindings
        guard matches(first, node, &trial), let length = matchPrefix(rest, nodes.dropFirst(), &trial, all: all) else { return nil }
        bindings = trial
        return 1 + length
    }
}
