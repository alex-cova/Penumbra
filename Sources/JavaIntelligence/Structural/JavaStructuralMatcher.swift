import Foundation

/// What a variable matched: the source nodes (one, or several for a list) and their text.
struct JavaStructuralBinding {
    var nodes: [SyntaxNode]
    var text: String
}

struct JavaStructuralBindings {
    var values: [String: JavaStructuralBinding] = [:]
}

/// One place the pattern matched: the nodes it covers (first to last) and what the variables bound.
struct JavaStructuralRawMatch {
    var first: SyntaxNode
    var last: SyntaxNode
    var bindings: JavaStructuralBindings

    var byteRange: Range<Int> { first.startByte..<last.endByte }
}

/// Matches a parsed pattern against source trees.
///
/// A source node matches a pattern node when they have the same type (an identifier and a type identifier count as
/// the same) and their children match in order, with these allowances: a placeholder matches any one node, or a run
/// of list items when its count says so; comments are ignored; a pattern with no modifiers, type parameters, `throws`,
/// `extends` or `implements` matches a declaration that has them; a call without a qualifier matches one with;
/// a pattern's modifiers need only be among the source's; a class body (or an `implements` list) in the pattern needs
/// each of its members somewhere in the source's, in any order; a declarator with no initializer in the pattern matches
/// one with.
struct JavaStructuralMatcher {
    let query: JavaStructuralQuery
    let pattern: JavaStructuralParsedPattern
    private let expressions: [String: NSRegularExpression]

    init(query: JavaStructuralQuery) throws {
        self.query = query
        pattern = try JavaStructuralParsedPattern.parse(query.pattern)
        var expressions: [String: NSRegularExpression] = [:]
        for variable in query.variables {
            guard let text = variable.textPattern, !text.isEmpty else { continue }
            guard let expression = try? NSRegularExpression(pattern: text) else {
                throw JavaStructuralError.invalidRegularExpression(variable: variable.name)
            }
            expressions[variable.name] = expression
        }
        self.expressions = expressions
    }

    private static let optionalWhenAbsent: Set<String> = [
        "modifiers", "type_parameters", "throws", "superclass", "super_interfaces", "permits", "dimensions"
    ]
    private static let quantifiedLists: [String: Set<String>] = [
        "argument_list": ["identifier"],
        "array_initializer": ["identifier"],
        "type_arguments": ["type_identifier", "identifier"],
        "inferred_parameters": ["identifier"]
    ]
    private static let statementLists: Set<String> = ["block", "constructor_body", "switch_block_statement_group"]

    // MARK: - Finding matches in a file

    func matches(in tree: JavaSyntaxTree) -> [JavaStructuralRawMatch] {
        findMatches(in: tree)
    }

    private func findMatches(in tree: JavaSyntaxTree) -> [JavaStructuralRawMatch] {
        var found: [JavaStructuralRawMatch] = []
        var seen = Set<String>()
        func add(_ match: JavaStructuralRawMatch) {
            guard seen.insert("\(match.byteRange.lowerBound)-\(match.byteRange.upperBound)").inserted else { return }
            found.append(match)
        }
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if Task.isCancelled { break }
            switch pattern.context {
            case .expression:
                if isCandidateExpression(node), let match = single(pattern.items[0], node) { add(match) }
            case .type:
                if isCandidateType(node), let match = single(pattern.items[0], node) { add(match) }
            case .typeDeclaration:
                if node.type.hasSuffix("_declaration"), isTypeLike(node.type), let match = single(pattern.items[0], node) { add(match) }
            case .statements:
                if let statements = statementList(of: node) {
                    var index = 0
                    while index < statements.count {
                        var bindings = JavaStructuralBindings()
                        if let used = matchSequence(
                            pattern.items[...], statements[index...], exact: false, list: "block", &bindings
                        ), used > 0 {
                            add(JavaStructuralRawMatch(first: statements[index], last: statements[index + used - 1], bindings: bindings))
                            index += used
                        } else {
                            index += 1
                        }
                    }
                }
            case .members:
                if let members = memberList(of: node) {
                    for match in memberMatches(in: members) { add(match) }
                }
            }
            stack.append(contentsOf: node.namedChildren.reversed())
        }
        return found.sorted { $0.byteRange.lowerBound < $1.byteRange.lowerBound }
    }

    private func single(_ patternNode: SyntaxNode, _ node: SyntaxNode) -> JavaStructuralRawMatch? {
        var bindings = JavaStructuralBindings()
        guard match(patternNode, node, &bindings) else { return nil }
        return JavaStructuralRawMatch(first: node, last: node, bindings: bindings)
    }

    private func isCandidateExpression(_ node: SyntaxNode) -> Bool {
        // A lone placeholder would match every node; keep it to the nodes that are expressions.
        let type = node.type
        return type.hasSuffix("_expression") || type.hasSuffix("_literal") || type == "identifier" || type == "method_invocation"
            || type == "field_access" || type == "array_access" || type == "this" || type == "true" || type == "false"
            || type == "method_reference"
    }

    private func isCandidateType(_ node: SyntaxNode) -> Bool {
        ["type_identifier", "generic_type", "array_type", "scoped_type_identifier", "integral_type", "floating_point_type", "boolean_type", "void_type"]
            .contains(node.type)
    }

    private func isTypeLike(_ type: String) -> Bool {
        ["class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"].contains(type)
    }

    private func statementList(of node: SyntaxNode) -> [SyntaxNode]? {
        guard Self.statementLists.contains(node.type) else { return nil }
        let items = node.namedChildren.filter { !$0.isComment && $0.type != "switch_label" }
        return items.isEmpty ? nil : items
    }

    private func memberList(of node: SyntaxNode) -> [SyntaxNode]? {
        switch node.type {
        case "class_body", "interface_body", "annotation_type_body", "enum_body_declarations":
            return node.namedChildren.filter { !$0.isComment }
        default:
            return nil
        }
    }

    /// One match per member for a one-member pattern; for several, each pattern member needs its own source member
    /// of the same body, and the match spans from the first to the last of them.
    private func memberMatches(in members: [SyntaxNode]) -> [JavaStructuralRawMatch] {
        if pattern.items.count == 1 {
            return members.compactMap { single(pattern.items[0], $0) }
        }
        var bindings = JavaStructuralBindings()
        var chosen: [SyntaxNode] = []
        guard assignMembers(pattern.items[...], members, used: [], chosen: &chosen, &bindings),
              let first = chosen.min(by: { $0.startByte < $1.startByte }), let last = chosen.max(by: { $0.endByte < $1.endByte })
        else { return [] }
        return [JavaStructuralRawMatch(first: first, last: last, bindings: bindings)]
    }

    private func assignMembers(
        _ patterns: ArraySlice<SyntaxNode>, _ members: [SyntaxNode], used: Set<Int>, chosen: inout [SyntaxNode],
        _ bindings: inout JavaStructuralBindings
    ) -> Bool {
        guard JavaStackSpace.hasRoom() else { return false }
        guard let head = patterns.first else { return true }
        for (index, member) in members.enumerated() where !used.contains(index) {
            var trial = bindings
            guard match(head, member, &trial) else { continue }
            var trialChosen = chosen + [member]
            if assignMembers(patterns.dropFirst(), members, used: used.union([index]), chosen: &trialChosen, &trial) {
                bindings = trial
                chosen = trialChosen
                return true
            }
        }
        return false
    }

    // MARK: - Matching one node

    private func significant(_ node: SyntaxNode) -> [SyntaxNode] {
        node.children.filter { !$0.isComment }
    }

    private func isNameLike(_ node: SyntaxNode) -> Bool {
        node.type == "identifier" || node.type == "type_identifier"
    }

    /// `$st$;` on its own: it stands for any one statement.
    private func loneStatementPlaceholder(_ node: SyntaxNode) -> String? {
        guard node.type == "expression_statement" else { return nil }
        let parts = node.namedChildren.filter { !$0.isComment }
        guard parts.count == 1 else { return nil }
        return JavaStructuralParsedPattern.placeholderName(parts[0])
    }

    func match(_ p: SyntaxNode, _ s: SyntaxNode, _ bindings: inout JavaStructuralBindings) -> Bool {
        guard JavaStackSpace.hasRoom() else { return false }
        if let name = JavaStructuralParsedPattern.placeholderName(p) { return bind(name, [s], &bindings) }
        if let name = loneStatementPlaceholder(p) { return bind(name, [s], &bindings) }
        if isNameLike(p), isNameLike(s) { return p.text == s.text }
        // `List` in a pattern matches `List<String>`; `List<$T$>` needs the arguments.
        if isNameLike(p), s.type == "generic_type", let base = s.namedChild(at: 0) { return match(p, base, &bindings) }
        guard p.type == s.type else { return false }
        // The shapes with rules of their own come first: `modifiers` made of tokens, an empty `{}` body or an empty
        // `()` have no named children and would otherwise be compared as plain text.
        switch p.type {
        case "modifiers":
            return matchModifiers(p, s, &bindings)
        case "class_body", "interface_body", "annotation_type_body", "enum_body_declarations", "type_list":
            return matchBody(p, s, &bindings)
        case "argument_list", "formal_parameters", "block", "array_initializer", "type_arguments", "inferred_parameters",
             "constructor_body", "switch_block", "switch_block_statement_group":
            return matchList(p, s, &bindings)
        case "method_invocation":
            return matchInvocation(p, s, &bindings)
        case "variable_declarator":
            return matchDeclarator(p, s, &bindings)
        default:
            break
        }
        if p.namedChildCount == 0 { return p.text == s.text }
        return matchPositional(p, s, &bindings)
    }

    private func matchPositional(_ p: SyntaxNode, _ s: SyntaxNode, _ bindings: inout JavaStructuralBindings) -> Bool {
        let patternChildren = significant(p)
        let sourceChildren = significant(s)
        var i = 0
        var j = 0
        while i < patternChildren.count {
            let pn = patternChildren[i]
            while j < sourceChildren.count, Self.optionalWhenAbsent.contains(sourceChildren[j].type), pn.type != sourceChildren[j].type { j += 1 }
            guard j < sourceChildren.count else { return false }
            let sn = sourceChildren[j]
            if pn.isNamed != sn.isNamed { return false }
            if pn.isNamed {
                guard match(pn, sn, &bindings) else { return false }
            } else if pn.type != sn.type {
                return false
            }
            i += 1
            j += 1
        }
        while j < sourceChildren.count {
            guard Self.optionalWhenAbsent.contains(sourceChildren[j].type) else { return false }
            j += 1
        }
        return true
    }

    private func matchInvocation(_ p: SyntaxNode, _ s: SyntaxNode, _ bindings: inout JavaStructuralBindings) -> Bool {
        if let patternObject = p.child(byFieldName: "object") {
            guard let sourceObject = s.child(byFieldName: "object"), match(patternObject, sourceObject, &bindings) else { return false }
        }
        guard let patternName = p.child(byFieldName: "name"), let sourceName = s.child(byFieldName: "name"),
              match(patternName, sourceName, &bindings) else { return false }
        guard let patternArguments = p.child(byFieldName: "arguments"), let sourceArguments = s.child(byFieldName: "arguments") else { return false }
        return match(patternArguments, sourceArguments, &bindings)
    }

    /// `int $x$` matches `int x = 5`: an initializer the pattern does not mention is not held against the source.
    private func matchDeclarator(_ p: SyntaxNode, _ s: SyntaxNode, _ bindings: inout JavaStructuralBindings) -> Bool {
        guard let patternName = p.child(byFieldName: "name"), let sourceName = s.child(byFieldName: "name"),
              match(patternName, sourceName, &bindings) else { return false }
        if let patternValue = p.child(byFieldName: "value") {
            guard let sourceValue = s.child(byFieldName: "value"), match(patternValue, sourceValue, &bindings) else { return false }
        }
        return true
    }

    private func matchModifiers(_ p: SyntaxNode, _ s: SyntaxNode, _ bindings: inout JavaStructuralBindings) -> Bool {
        let sourceModifiers = significant(s)
        for wanted in significant(p) {
            if wanted.isNamed {
                guard let found = sourceModifiers.first(where: { $0.isNamed && $0.type == wanted.type }) else { return false }
                var trial = bindings
                guard match(wanted, found, &trial) else { return false }
                bindings = trial
            } else {
                guard sourceModifiers.contains(where: { !$0.isNamed && $0.type == wanted.type }) else { return false }
            }
        }
        return true
    }

    private func matchBody(_ p: SyntaxNode, _ s: SyntaxNode, _ bindings: inout JavaStructuralBindings) -> Bool {
        let wanted = p.namedChildren.filter { !$0.isComment }
        let members = s.namedChildren.filter { !$0.isComment }
        var chosen: [SyntaxNode] = []
        return assignMembers(wanted[...], members, used: [], chosen: &chosen, &bindings)
    }

    private func matchList(_ p: SyntaxNode, _ s: SyntaxNode, _ bindings: inout JavaStructuralBindings) -> Bool {
        var patternItems = p.namedChildren.filter { !$0.isComment }
        var sourceItems = s.namedChildren.filter { !$0.isComment }
        if p.type == "switch_block_statement_group" {
            patternItems = patternItems.filter { $0.type != "switch_label" }
            sourceItems = sourceItems.filter { $0.type != "switch_label" }
        }
        var trial = bindings
        guard matchSequence(patternItems[...], sourceItems[...], exact: true, list: p.type, &trial) != nil else { return false }
        bindings = trial
        return true
    }

    // MARK: - Sequences with variable-length placeholders

    /// The name of the variable a list item stands for when that variable has its own count; such an item takes
    /// `min...max` source items. Anything else is matched one to one.
    private func quantifier(of item: SyntaxNode, in list: String) -> (name: String, variable: JavaStructuralVariable)? {
        var name: String?
        switch item.type {
        case "identifier", "type_identifier":
            if let candidate = JavaStructuralParsedPattern.placeholderName(item), Self.quantifiedLists[list]?.contains(item.type) == true {
                name = candidate
            }
        case "expression_statement":
            if Self.statementLists.contains(list) { name = loneStatementPlaceholder(item) }
        case "formal_parameter":
            if list == "formal_parameters", let type = item.child(byFieldName: "type"), JavaStructuralParsedPattern.placeholderName(type) != nil,
               let nameNode = item.child(byFieldName: "name") {
                name = JavaStructuralParsedPattern.placeholderName(nameNode)
            }
        default:
            break
        }
        guard let name else { return nil }
        let variable = query.variable(name)
        return variable.hasDefaultCount ? nil : (name, variable)
    }

    /// How many source items the pattern items consumed, or nil. `exact` demands the whole source list.
    func matchSequence(
        _ patterns: ArraySlice<SyntaxNode>, _ sources: ArraySlice<SyntaxNode>, exact: Bool, list: String,
        _ bindings: inout JavaStructuralBindings
    ) -> Int? {
        guard JavaStackSpace.hasRoom() else { return nil }
        guard let head = patterns.first else { return exact ? (sources.isEmpty ? 0 : nil) : 0 }
        if let (name, variable) = quantifier(of: head, in: list) {
            let most = min(variable.maxCount ?? sources.count, sources.count)
            guard most >= variable.minCount else { return nil }
            for count in stride(from: most, through: variable.minCount, by: -1) {
                var trial = bindings
                guard bind(name, Array(sources.prefix(count)), &trial),
                      let rest = matchSequence(patterns.dropFirst(), sources.dropFirst(count), exact: exact, list: list, &trial) else { continue }
                bindings = trial
                return count + rest
            }
            return nil
        }
        guard let first = sources.first else { return nil }
        var trial = bindings
        guard match(head, first, &trial),
              let rest = matchSequence(patterns.dropFirst(), sources.dropFirst(), exact: exact, list: list, &trial) else { return nil }
        bindings = trial
        return 1 + rest
    }

    // MARK: - Variables

    private func bind(_ name: String, _ nodes: [SyntaxNode], _ bindings: inout JavaStructuralBindings) -> Bool {
        let text: String
        if let first = nodes.first, let last = nodes.last {
            text = nodes.count == 1 ? first.text : first.tree.text(in: first.startByte..<last.endByte)
        } else {
            text = ""
        }
        if let expression = expressions[name] {
            let length = (text as NSString).length
            let full = expression.firstMatch(in: text, options: [.anchored], range: NSRange(location: 0, length: length))?.range.length == length
            if full == query.variable(name).negatesTextPattern { return false }
        }
        if let existing = bindings.values[name] {
            guard existing.nodes.count == nodes.count, zip(existing.nodes, nodes).allSatisfy({ equivalent($0, $1) }) else { return false }
            return true
        }
        bindings.values[name] = JavaStructuralBinding(nodes: nodes, text: text)
        return true
    }

    /// Whether two source nodes are the same code, comments aside.
    private func equivalent(_ a: SyntaxNode, _ b: SyntaxNode) -> Bool {
        var stack = [(a, b)]
        while let (a, b) = stack.popLast() {
            if isNameLike(a), isNameLike(b) {
                guard a.text == b.text else { return false }
                continue
            }
            guard a.type == b.type else { return false }
            if a.namedChildCount == 0, b.namedChildCount == 0 {
                guard a.text == b.text else { return false }
                continue
            }
            let ac = significant(a)
            let bc = significant(b)
            guard ac.count == bc.count else { return false }
            for (x, y) in zip(ac, bc).reversed() {
                if x.isNamed {
                    guard y.isNamed else { return false }
                    stack.append((x, y))
                } else if y.isNamed || x.type != y.type {
                    return false
                }
            }
        }
        return true
    }
}
