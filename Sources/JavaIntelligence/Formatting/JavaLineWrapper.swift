import Foundation

/// What to do with a construct when its line is too long.
public enum JavaWrapStyle: Sendable, Equatable {
    /// Leave it on one line, however long.
    case never
    /// Break only as often as needed to make the lines fit.
    case wrapIfLong
    /// Put every element on its own line (a list: the first one too) as soon as any break is needed.
    case chopDownIfLong
}

/// When and how ``JavaFormatter`` breaks a line that is too long. Without these options it never changes a line
/// break.
public struct JavaWrapOptions: Sendable, Equatable {
    /// The last column code may reach; a longer line is broken.
    public var rightMargin: Int
    /// How wide a tab counts when a line's width is measured.
    public var tabWidth: Int
    public var arguments: JavaWrapStyle
    public var parameters: JavaWrapStyle
    /// `a.b().c().d()`: a break goes before a `.`.
    public var chainedCalls: JavaWrapStyle
    /// A break goes before the operator.
    public var binaryExpressions: JavaWrapStyle
    /// A break goes before `?` and `:`.
    public var ternaries: JavaWrapStyle
    /// A break goes after `=`.
    public var assignments: JavaWrapStyle
    /// `extends`, `implements`, `permits` and `throws`, and the lists after them.
    public var declarationClauses: JavaWrapStyle

    public init(rightMargin: Int = 120, tabWidth: Int = 4, style: JavaWrapStyle = .wrapIfLong) {
        self.rightMargin = rightMargin
        self.tabWidth = tabWidth
        arguments = style
        parameters = style
        chainedCalls = style == .chopDownIfLong ? .wrapIfLong : style
        binaryExpressions = style == .chopDownIfLong ? .wrapIfLong : style
        ternaries = style == .chopDownIfLong ? .wrapIfLong : style
        assignments = style == .chopDownIfLong ? .wrapIfLong : style
        declarationClauses = style == .chopDownIfLong ? .wrapIfLong : style
    }
}

/// Breaks the lines of already formatted Java that run past the right margin. It only inserts line breaks and the
/// indentation after them, so the code does not change, and it leaves a line alone that has nowhere to break.
///
/// A line is broken at the best of the places its syntax allows, which are, outermost first: before `extends`,
/// `implements` or `throws`; before a `.` in a chain of calls; before `?` and `:`; before a binary operator (the
/// lowest precedence first); between the elements of a list of arguments or parameters; after `=`. Deeper places
/// (inside the parentheses of an argument) come after shallower ones, and among equals the rightmost that still fits
/// wins. A continuation line is indented like the layout pass indents one, so formatting the result again changes
/// nothing. Strings, comments and text blocks are never split, and a line comment at the end does not count towards
/// the width.
enum JavaLineWrapper {
    struct Result {
        var text: String
        /// Where the lines of `lines` ended up in the output, when `lines` was given.
        var outputLines: Range<Int>?
    }

    private struct Token {
        let node: SyntaxNode
        let text: String
        let start: Int
        let end: Int
        let startLine: Int
        let endLine: Int
        var isLineComment: Bool { node.type == "line_comment" }
        var isComment: Bool { node.type == "line_comment" || node.type == "block_comment" }
    }

    private enum Kind {
        case clause
        case chain(chain: Int)
        case ternary
        case binary(precedence: Int)
        case element(list: Int, isFirst: Bool)
        case assignment
    }

    private struct Candidate {
        let index: Int
        let kind: Kind
        let cost: Int
        let style: JavaWrapStyle
    }

    private static let atomicTypes: Set<String> = ["string_literal", "character_literal", "text_block", "block_comment", "line_comment"]
    private static let listTypes: Set<String> = [
        "argument_list", "formal_parameters", "array_initializer", "inferred_parameters", "annotation_argument_list", "type_list", "throws"
    ]
    private static let nestingTypes: Set<String> = [
        "argument_list", "formal_parameters", "parenthesized_expression", "array_initializer", "annotation_argument_list",
        "inferred_parameters", "type_arguments", "lambda_expression", "switch_expression", "ternary_expression"
    ]
    private static let braceContainers: Set<String> = [
        "block", "class_body", "interface_body", "enum_body", "annotation_type_body", "switch_block",
        "array_initializer", "element_value_array_initializer", "constructor_body", "switch_block_statement_group"
    ]
    private static let bracelessBodyParents: Set<String> = [
        "if_statement", "for_statement", "enhanced_for_statement", "while_statement", "do_statement"
    ]
    private static let precedence: [String: Int] = [
        "||": 0, "&&": 1, "|": 2, "^": 2, "&": 2, "==": 3, "!=": 3, "<": 3, ">": 3, "<=": 3, ">=": 3, "instanceof": 3,
        "<<": 4, ">>": 4, ">>>": 4, "+": 4, "-": 4, "*": 5, "/": 5, "%": 5
    ]

    static func wrap(
        _ text: String, options: JavaFormattingOptions, wrapping: JavaWrapOptions, lines selected: ClosedRange<Int>? = nil
    ) -> Result? {
        guard let tree = JavaSyntaxParser().parse(text), !tree.rootNode.hasError else { return nil }
        let wrapper = Wrapper(text: text, tree: tree, options: options, wrapping: wrapping)
        return wrapper.run(lines: selected)
    }

    private final class Wrapper {
        let bytes: [UInt8]
        let lineEnding: String
        let options: JavaFormattingOptions
        let wrapping: JavaWrapOptions
        var lineStarts: [Int] = [0]
        var tokens: [Token] = []
        /// The lines already broken, by original line: where each piece starts (a byte offset) and how it is indented.
        /// A later line measures its continuations from these.
        var wrappedPieces: [Int: [(start: Int, indent: String)]] = [:]

        init(text: String, tree: JavaSyntaxTree, options: JavaFormattingOptions, wrapping: JavaWrapOptions) {
            bytes = tree.sourceBytes
            lineEnding = text.contains("\r\n") ? "\r\n" : "\n"
            self.options = options
            self.wrapping = wrapping
            for (index, byte) in bytes.enumerated() where byte == 10 { lineStarts.append(index + 1) }
            var found: [Token] = []
            var stack = [tree.rootNode]
            while let node = stack.popLast() {
                if JavaLineWrapper.atomicTypes.contains(node.type) || node.childCount == 0 {
                    guard node.endByte > node.startByte else { continue }
                    found.append(Token(
                        node: node, text: node.text, start: node.startByte, end: node.endByte,
                        startLine: JavaLineWrapper.line(of: node.startByte, in: lineStarts),
                        endLine: JavaLineWrapper.line(of: max(node.startByte, node.endByte - 1), in: lineStarts)
                    ))
                } else {
                    stack.append(contentsOf: node.children.reversed())
                }
            }
            tokens = found
        }

        // MARK: Lines

        func lineText(_ line: Int) -> String {
            let start = lineStarts[line]
            var end = line + 1 < lineStarts.count ? lineStarts[line + 1] - 1 : bytes.count
            if end > start, bytes[end - 1] == 13 { end -= 1 }
            return String(decoding: bytes[start..<max(start, end)], as: UTF8.self)
        }

        func width(_ text: String) -> Int {
            text.reduce(0) { $0 + ($1 == "\t" ? wrapping.tabWidth : 1) }
        }

        func slice(_ from: Int, _ to: Int) -> String {
            String(decoding: bytes[from..<to], as: UTF8.self)
        }

        func run(lines selected: ClosedRange<Int>?) -> Result {
            var byLine: [[Token]] = Array(repeating: [], count: lineStarts.count)
            for token in tokens { byLine[token.startLine].append(token) }
            var output: [String] = []
            var start: Int?
            var end: Int?
            for line in 0..<lineStarts.count {
                if let selected, line == selected.lowerBound { start = output.count }
                if (selected?.contains(line) ?? true), let wrapped = wrapLine(byLine[line], text: lineText(line)) {
                    output += wrapped
                } else {
                    output.append(lineText(line))
                }
                if let selected, line == selected.upperBound { end = output.count }
            }
            var range: Range<Int>?
            if let start, let end { range = start..<end }
            return Result(text: output.joined(separator: lineEnding), outputLines: range)
        }

        // MARK: One line

        private func wrapLine(_ lineTokens: [Token], text: String) -> [String]? {
            guard lineTokens.count > 1, lineTokens.allSatisfy({ $0.endLine == $0.startLine }) else { return nil }
            let lineNumber = lineTokens[0].startLine
            let indent = String(decoding: bytes[lineStarts[lineNumber]..<lineTokens[0].start], as: UTF8.self)
            guard indent.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
            // A line comment at the end is not part of the code that has to fit.
            var code = lineTokens
            if let last = code.last, last.isLineComment { code.removeLast() }
            guard code.count > 1 else { return nil }
            let full = width(indent) + width(slice(code[0].start, code[code.count - 1].end))
            guard full > wrapping.rightMargin else { return nil }

            let candidates = candidatesOf(code)
            guard !candidates.isEmpty else { return nil }
            let unit = String(repeating: options.indentUnit, count: max(0, options.continuationLevels))

            func fits(_ a: Int, _ b: Int, indent: String) -> Bool {
                width(indent) + width(slice(code[a].start, code[b - 1].end)) <= wrapping.rightMargin
            }

            // How a piece is indented depends on which piece its statement starts in, so the indents are only known
            // once the breaks are. The first pass guesses from the line as it is; a second one, if a piece does not
            // fit with its true indent, uses the indents the first one produced.
            var known: [Int: String] = [:]
            var breaks: [Int] = []
            var indents: [Int: String] = [:]
            for _ in 0..<3 {
                func indentFor(_ index: Int) -> String { known[index] ?? (estimate(of: code[index], lineIndent: indent) + unit) }

                /// The break indices (each starts a new line) that make `a..<b` fit, with `first` for its first line.
                func solve(_ a: Int, _ b: Int, first: String, depth: Int) -> [Int] {
                    guard b - a > 1, depth < 40, !fits(a, b, indent: first) else { return [] }
                    var best: Candidate?
                    var overflow: Candidate?
                    for candidate in candidates where candidate.index > a && candidate.index < b {
                        if fits(a, candidate.index, indent: first) {
                            if let current = best, candidate.cost > current.cost { continue }
                            best = candidate
                        } else if overflow == nil {
                            overflow = candidate
                        }
                    }
                    guard let choice = best ?? overflow else { return [] }
                    var cuts = [choice.index]
                    if choice.style == .chopDownIfLong { cuts = chopDown(around: choice, in: candidates, range: a..<b) }
                    let bounds = [a] + cuts.sorted() + [b]
                    var result: [Int] = []
                    for position in 0..<(bounds.count - 1) {
                        let from = bounds[position]
                        if from != a { result.append(from) }
                        result += solve(from, bounds[position + 1], first: from == a ? first : indentFor(from), depth: depth + 1)
                    }
                    return result
                }

                breaks = Array(Set(solve(0, code.count, first: indent, depth: 0))).sorted()
                guard !breaks.isEmpty else { return nil }
                indents = actualIndents(breaks: breaks, code: code, lineNumber: lineNumber, lineIndent: indent, unit: unit)
                let bounds = [0] + breaks + [code.count]
                let allFit = (0..<(bounds.count - 1)).allSatisfy { position in
                    fits(bounds[position], bounds[position + 1], indent: position == 0 ? indent : (indents[bounds[position]] ?? indent))
                }
                if allFit || indents.allSatisfy({ known[$0.key] == $0.value }) { break }
                known = indents
            }

            var lines: [String] = []
            let bounds = [0] + breaks + [code.count]
            var pieces: [(start: Int, indent: String)] = []
            for position in 0..<(bounds.count - 1) {
                let from = bounds[position]
                let to = bounds[position + 1]
                let isLast = position == bounds.count - 2
                // The trailing line comment, if any, stays on the last line with its own spacing.
                let endByte = isLast ? lineTokens[lineTokens.count - 1].end : code[to - 1].end
                let pieceIndent = position == 0 ? indent : (indents[from] ?? indent)
                pieces.append((code[from].start, pieceIndent))
                lines.append(pieceIndent + slice(code[from].start, endByte))
            }
            wrappedPieces[lineNumber] = pieces
            return lines
        }

        /// Every break the first one chosen stands for when its list is chopped down.
        private func chopDown(around choice: Candidate, in candidates: [Candidate], range: Range<Int>) -> [Int] {
            switch choice.kind {
            case .element(let list, _):
                return candidates.filter {
                    if case .element(let other, _) = $0.kind { return other == list && range.contains($0.index) && $0.index > range.lowerBound }
                    return false
                }.map(\.index)
            case .chain(let chain):
                return candidates.filter {
                    if case .chain(let other) = $0.kind { return other == chain && range.contains($0.index) && $0.index > range.lowerBound }
                    return false
                }.map(\.index)
            default:
                return [choice.index]
            }
        }

        // MARK: Where a line may break

        private func style(for kind: Kind) -> JavaWrapStyle {
            switch kind {
            case .clause: return wrapping.declarationClauses
            case .chain: return wrapping.chainedCalls
            case .ternary: return wrapping.ternaries
            case .binary: return wrapping.binaryExpressions
            case .assignment: return wrapping.assignments
            case .element: return .wrapIfLong
            }
        }

        private func candidatesOf(_ code: [Token]) -> [Candidate] {
            var found: [Candidate] = []
            for index in 1..<code.count {
                let token = code[index]
                let previous = code[index - 1]
                guard !token.isComment, !previous.isLineComment, let (kind, base) = classify(token, after: previous) else { continue }
                var style = style(for: kind)
                if case .element(let list, _) = kind {
                    style = listStyle(of: listNode(containing: token.node, id: list))
                }
                guard style != .never else { continue }
                found.append(Candidate(index: index, kind: kind, cost: nestingDepth(of: token.node) * 100 + base, style: style))
            }
            // Chopping a list down also breaks before its first element, which follows the `(`.
            for index in 1..<code.count where code[index - 1].text == "(" || code[index - 1].text == "{" {
                let token = code[index]
                guard let element = elementNode(containing: token.node), element.startByte == token.start,
                      let list = element.parent, JavaLineWrapper.listTypes.contains(list.type), !token.isComment else { continue }
                let key = list.startByte
                let style = listStyle(of: list)
                guard style == .chopDownIfLong, !found.contains(where: { $0.index == index }) else { continue }
                found.append(Candidate(
                    index: index, kind: .element(list: key, isFirst: true), cost: nestingDepth(of: token.node) * 100 + 30, style: style
                ))
            }
            return found.sorted { $0.index < $1.index }
        }

        private func listStyle(of list: SyntaxNode?) -> JavaWrapStyle {
            switch list?.type {
            case "formal_parameters", "inferred_parameters": return wrapping.parameters
            case "type_list", "throws": return wrapping.declarationClauses
            default: return wrapping.arguments
            }
        }

        private func listNode(containing node: SyntaxNode, id: Int) -> SyntaxNode? {
            var current: SyntaxNode? = node
            while let next = current {
                if JavaLineWrapper.listTypes.contains(next.type), next.startByte == id { return next }
                current = next.parent
            }
            return nil
        }

        /// The child of a list that holds `node`.
        private func elementNode(containing node: SyntaxNode) -> SyntaxNode? {
            var current: SyntaxNode? = node
            while let next = current {
                if let parent = next.parent, JavaLineWrapper.listTypes.contains(parent.type), next.isNamed { return next }
                current = next.parent
            }
            return nil
        }

        private func classify(_ token: Token, after previous: Token) -> (Kind, Int)? {
            let node = token.node
            let parent = node.parent
            let text = token.text
            // A list's element, after the comma.
            if previous.text == ",", let element = elementNode(containing: node), element.startByte == token.start,
               let list = element.parent, JavaLineWrapper.listTypes.contains(list.type) {
                return (.element(list: list.startByte, isFirst: false), 30)
            }
            if ["extends", "implements", "permits", "throws"].contains(text), !node.isNamed,
               ["superclass", "super_interfaces", "extends_interfaces", "permits", "throws"].contains(parent?.type ?? "") {
                return (.clause, 5)
            }
            if text == ".", !node.isNamed, parent?.type == "method_invocation", let invocation = parent, isChained(invocation) {
                return (.chain(chain: chainRoot(of: invocation).startByte), 10)
            }
            if (text == "?" || text == ":"), !node.isNamed, parent?.type == "ternary_expression" { return (.ternary, 12) }
            if !node.isNamed, parent?.type == "binary_expression", let weight = JavaLineWrapper.precedence[text] {
                return (.binary(precedence: weight), 20 + weight)
            }
            if previous.text == "=" || ["+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", ">>>="].contains(previous.text),
               ["variable_declarator", "assignment_expression"].contains(previous.node.parent?.type ?? "") {
                return (.assignment, 150)
            }
            return nil
        }

        /// A call on another call's result (`.c()` in `a.b().c()`). The first call stays with its receiver, so
        /// `builder.append(x)` is never split from `builder`.
        private func isChained(_ invocation: SyntaxNode) -> Bool {
            invocation.child(byFieldName: "object")?.type == "method_invocation"
        }

        private func chainRoot(of invocation: SyntaxNode) -> SyntaxNode {
            var root = invocation
            while let parent = root.parent, parent.type == "method_invocation",
                  parent.child(byFieldName: "object")?.byteRange == root.byteRange { root = parent }
            return root
        }

        /// How many brackets (a call's arguments, parentheses, an initializer…) the token is inside, up to its statement.
        private func nestingDepth(of node: SyntaxNode) -> Int {
            var depth = 0
            var current = node.parent
            while let next = current {
                if JavaLineWrapper.braceContainers.contains(next.type), next.type != "array_initializer" { break }
                if JavaLineWrapper.nestingTypes.contains(next.type) { depth += 1 }
                current = next.parent
            }
            return depth
        }

        // MARK: Indentation of a continuation

        /// The statement, member or element a token belongs to, and the brace container (or `program`, or a
        /// control statement with no braces) that holds it: the same walk the layout pass makes.
        private func holder(of token: Token) -> (item: SyntaxNode, container: SyntaxNode?) {
            var item = token.node
            var current = token.node.parent
            while let container = current {
                if container.type == "program" || JavaLineWrapper.braceContainers.contains(container.type) {
                    if item.type == "enum_body_declarations",
                       let inner = item.children.first(where: { $0.startByte <= token.start && token.start < $0.endByte }) { item = inner }
                    if container.type == "switch_block_statement_group", container.startByte == item.startByte {
                        item = container
                        current = container.parent
                        continue
                    }
                    return (item, container)
                }
                if JavaLineWrapper.bracelessBodyParents.contains(container.type), item.type != "block",
                   ["consequence", "alternative", "body"].contains(where: { container.child(byFieldName: $0)?.byteRange == item.byteRange }) {
                    return (item, container)
                }
                item = container
                current = container.parent
            }
            return (item, nil)
        }

        /// The indentation a continuation would get if the line were measured as it is now.
        private func estimate(of token: Token, lineIndent: String) -> String {
            let (item, _) = holder(of: token)
            return item.startByte >= lineStarts[JavaLineWrapper.line(of: token.start, in: lineStarts)]
                ? lineIndent : leadingWhitespace(ofLineAt: item.startByte)
        }

        /// How each piece that a break starts is indented, as the layout pass will indent it: a token that begins its
        /// statement or element sits one level in from the container; any other is a continuation of the line its
        /// statement starts on, as that line is indented after the breaks.
        private func actualIndents(
            breaks: [Int], code: [Token], lineNumber: Int, lineIndent: String, unit: String
        ) -> [Int: String] {
            var result: [Int: String] = [:]
            func indentOfLine(containing byte: Int) -> String {
                let original = JavaLineWrapper.line(of: byte, in: lineStarts)
                if original == lineNumber {
                    let start = ([0] + breaks).last { code[$0].start <= byte } ?? 0
                    return start == 0 ? lineIndent : (result[start] ?? lineIndent)
                }
                if let pieces = wrappedPieces[original] { return pieces.last { $0.start <= byte }?.indent ?? "" }
                return leadingWhitespace(ofLineAt: byte)
            }
            for index in breaks {
                let token = code[index]
                let (item, container) = holder(of: token)
                if let container, container.type != "program", item.startByte == token.start {
                    // Starts an element of a brace container (an array initializer's): one level in from the line the
                    // container's brace is on.
                    result[index] = indentOfLine(containing: container.startByte) + options.indentUnit
                } else {
                    result[index] = indentOfLine(containing: item.startByte) + unit
                }
            }
            return result
        }

        private func leadingWhitespace(ofLineAt offset: Int) -> String {
            let line = JavaLineWrapper.line(of: offset, in: lineStarts)
            var end = lineStarts[line]
            while end < bytes.count, bytes[end] == 32 || bytes[end] == 9 { end += 1 }
            return String(decoding: bytes[lineStarts[line]..<end], as: UTF8.self)
        }
    }

    static func line(of offset: Int, in starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }
}
