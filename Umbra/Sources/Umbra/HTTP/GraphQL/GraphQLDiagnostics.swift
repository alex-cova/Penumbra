import EditorIntelligence
import Foundation

struct GraphQLIssue: Equatable, Sendable {
    var message: String
    var range: Range<Int>
    var code: String
}

/// Walks a GraphQL document against a schema: unknown fields, missing required arguments, and
/// variable types that do not match the argument or the JSON variables object.
enum GraphQLDiagnostics {
    static func diagnose(document: String, schema: GraphQLSchema) -> [GraphQLIssue] {
        var walker = Walker(schema: schema, tokens: GraphQLLexer.lex(document).tokens, document: document)
        walker.run()
        return walker.issues
    }

    /// The schema field under `caretUTF16` in `document`, if the caret is on a field name.
    static func field(at caretUTF16: Int, in document: String, schema: GraphQLSchema) -> (field: GraphQLField, parent: String, range: Range<Int>)? {
        var walker = Walker(schema: schema, tokens: GraphQLLexer.lex(document).tokens, document: document)
        walker.run()
        return walker.fields.first { $0.range.contains(caretUTF16) || $0.range.upperBound == caretUTF16 }
            .map { ($0.field, $0.parent, $0.range) }
    }

    private struct FoundField {
        var field: GraphQLField
        var parent: String
        var range: Range<Int>
    }

    private struct VariableDefinition {
        var name: String
        var typeName: String
        var isRequired: Bool
        var range: Range<Int>
    }

    private struct Frame {
        enum Kind {
            case selection
            case arguments
            case objectValue
            case list
            case variableDefinitions
        }

        var kind: Kind
        var typeName: String?
        var field: GraphQLField?
        var used: Set<String> = []
        var currentName: String?
        var currentType: GraphQLTypeRef?
        var valueGiven = false
        var pendingField: GraphQLField?
        var pendingFieldToken: GraphQLToken?
        /// True after `(` so a provided required argument is not reported missing again.
        var pendingHadArguments = false
        var pendingCondition: String?
        var afterSpread = false
        var argumentRange: Range<Int>?
        /// Variable definitions: past the `=` of a default value.
        var inDefault = false
    }

    private struct Walker {
        let schema: GraphQLSchema
        let tokens: [GraphQLToken]
        let document: String
        var issues: [GraphQLIssue] = []
        var fields: [FoundField] = []
        var stack: [Frame] = []
        var variables: [String: VariableDefinition] = [:]
        var operation: String?
        var isFragment = false
        var fragmentType: String?
        var operationFinished = false
        var isInVariablesJSON = false
        var jsonTokensStart: Int?

        mutating func run() {
            var index = 0
            while index < tokens.count {
                if isInVariablesJSON {
                    jsonTokensStart = index
                    break
                }
                let token = tokens[index]
                let next = index + 1 < tokens.count ? tokens[index + 1] : nil
                if stack.isEmpty {
                    consumeTopLevel(token, next: next, index: &index)
                } else {
                    consume(token, next: next, index: &index)
                }
                index += 1
            }
            finishOpenFields()
            if let jsonTokensStart {
                checkJSONVariables(from: jsonTokensStart)
            }
        }

        mutating func consumeTopLevel(_ token: GraphQLToken, next: GraphQLToken?, index: inout Int) {
            switch token.kind {
            case .name:
                switch token.text {
                case "query", "mutation", "subscription":
                    operation = token.text
                    isFragment = false
                    operationFinished = false
                    variables = [:]
                case "fragment":
                    isFragment = true
                    operation = nil
                    operationFinished = false
                    fragmentType = nil
                case "on" where isFragment:
                    if let next, next.kind == .name {
                        fragmentType = next.text
                        index += 1
                    }
                default:
                    break
                }
            case .punctuator:
                switch token.text {
                case "(":
                    stack.append(Frame(kind: .variableDefinitions))
                case "{":
                    if operationFinished || next?.kind == .string {
                        isInVariablesJSON = true
                        return
                    }
                    let typeName = isFragment ? fragmentType : schema.rootTypeName(for: operation ?? "query")
                    stack.append(Frame(kind: .selection, typeName: typeName))
                default:
                    break
                }
            default:
                break
            }
        }

        mutating func consume(_ token: GraphQLToken, next: GraphQLToken?, index: inout Int) {
            let top = stack.count - 1
            switch stack[top].kind {
            case .selection:
                consumeInSelection(token, next: next, index: &index)
            case .arguments, .objectValue:
                consumeInValues(token, next: next, index: &index)
            case .list:
                consumeInList(token, index: &index)
            case .variableDefinitions:
                consumeInVariableDefinitions(token, next: next, index: &index)
            }
        }

        mutating func consumeInSelection(_ token: GraphQLToken, next: GraphQLToken?, index: inout Int) {
            let top = stack.count - 1
            switch token.kind {
            case .spread:
                finishPendingField(on: top)
                stack[top].afterSpread = true
                stack[top].pendingCondition = nil
            case .name:
                if let next, next.isPunctuator(":") {
                    index += 1
                    return
                }
                if token.text == "on", stack[top].afterSpread, stack[top].pendingCondition == nil {
                    if let next, next.kind == .name {
                        stack[top].pendingCondition = next.text
                        stack[top].afterSpread = false
                        index += 1
                    }
                    return
                }
                if stack[top].afterSpread {
                    stack[top].afterSpread = false
                    return
                }
                finishPendingField(on: top)
                guard let parent = stack[top].typeName else { return }
                if token.text == "__typename" {
                    let field = GraphQLField(
                        name: "__typename",
                        arguments: [],
                        type: GraphQLTypeRef(name: "String", display: "String!", isRequired: true)
                    )
                    stack[top].pendingField = field
                    stack[top].pendingFieldToken = token
                    fields.append(FoundField(field: field, parent: parent, range: token.range))
                    return
                }
                if let field = schema.fields(of: parent).first(where: { $0.name == token.text }) {
                    stack[top].pendingField = field
                    stack[top].pendingFieldToken = token
                    fields.append(FoundField(field: field, parent: parent, range: token.range))
                } else if schema.types[parent] != nil {
                    issues.append(GraphQLIssue(
                        message: "Unknown field \"\(token.text)\" on type \(parent).",
                        range: token.range,
                        code: "graphql.unknownField"
                    ))
                    stack[top].pendingField = nil
                    stack[top].pendingFieldToken = token
                }
            case .punctuator:
                switch token.text {
                case "(":
                    let field = stack[top].pendingField
                    stack[top].pendingHadArguments = true
                    stack.append(Frame(kind: .arguments, typeName: stack[top].typeName, field: field))
                case "{":
                    let pendingType = stack[top].pendingField?.type.name
                    finishPendingField(on: top)
                    let typeName: String?
                    if let condition = stack[top].pendingCondition {
                        typeName = condition
                    } else if stack[top].afterSpread {
                        typeName = stack[top].typeName
                    } else {
                        typeName = pendingType
                    }
                    stack[top].pendingCondition = nil
                    stack[top].afterSpread = false
                    stack.append(Frame(kind: .selection, typeName: typeName))
                case "}":
                    finishPendingField(on: top)
                    stack.removeLast()
                    if stack.isEmpty {
                        operationFinished = true
                        operation = nil
                        isFragment = false
                        fragmentType = nil
                    }
                default:
                    break
                }
            default:
                break
            }
        }

        mutating func consumeInValues(_ token: GraphQLToken, next: GraphQLToken?, index: inout Int) {
            let top = stack.count - 1
            switch token.kind {
            case .name:
                if let next, next.isPunctuator(":"), stack[top].currentName == nil || stack[top].valueGiven {
                    finishPendingArgument(on: top)
                    stack[top].currentName = token.text
                    stack[top].used.insert(token.text)
                    stack[top].currentType = expectedType(for: token.text, frame: stack[top])
                    stack[top].valueGiven = false
                    stack[top].argumentRange = token.range
                    if stack[top].kind == .arguments, let field = stack[top].field,
                       !field.arguments.contains(where: { $0.name == token.text }) {
                        issues.append(GraphQLIssue(
                            message: "Unknown argument \"\(token.text)\" on field \(field.name).",
                            range: token.range,
                            code: "graphql.unknownArgument"
                        ))
                    }
                    index += 1
                } else {
                    stack[top].valueGiven = true
                }
            case .string, .blockString, .number:
                stack[top].valueGiven = true
            case .punctuator:
                switch token.text {
                case "$":
                    if let next, next.kind == .name {
                        checkVariableUse(name: next.text, expected: stack[top].currentType, range: next.range)
                        index += 1
                    }
                    stack[top].valueGiven = true
                case "[":
                    stack.append(Frame(kind: .list, typeName: stack[top].currentType?.name, currentType: stack[top].currentType))
                case "{":
                    stack.append(Frame(kind: .objectValue, typeName: stack[top].currentType?.name, currentType: stack[top].currentType))
                case ")", "}":
                    finishPendingArgument(on: top)
                    let frame = stack.removeLast()
                    if frame.kind == .arguments {
                        checkRequiredArguments(frame)
                    }
                    markValueGiven()
                default:
                    break
                }
            default:
                break
            }
        }

        mutating func consumeInList(_ token: GraphQLToken, index: inout Int) {
            let top = stack.count - 1
            guard token.kind == .punctuator else { return }
            switch token.text {
            case "[":
                stack.append(Frame(kind: .list, typeName: stack[top].typeName, currentType: stack[top].currentType))
            case "{":
                stack.append(Frame(kind: .objectValue, typeName: stack[top].typeName, currentType: stack[top].currentType))
            case "]":
                stack.removeLast()
                markValueGiven()
            default:
                break
            }
        }

        mutating func consumeInVariableDefinitions(_ token: GraphQLToken, next: GraphQLToken?, index: inout Int) {
            let top = stack.count - 1
            switch token.kind {
            case .name:
                if stack[top].inDefault {
                    return
                }
                if stack[top].currentName != nil, !stack[top].valueGiven {
                    let typeName = token.text
                    if schema.types[typeName] == nil, !GraphQLSchema.builtInScalars.contains(typeName) {
                        issues.append(GraphQLIssue(
                            message: "Unknown type \"\(typeName)\".",
                            range: token.range,
                            code: "graphql.unknownType"
                        ))
                    }
                    if let name = stack[top].currentName {
                        var definition = variables[name] ?? VariableDefinition(
                            name: name, typeName: typeName, isRequired: false, range: token.range
                        )
                        definition.typeName = typeName
                        variables[name] = definition
                    }
                    stack[top].valueGiven = true
                }
            case .punctuator:
                switch token.text {
                case "$":
                    stack[top].inDefault = false
                    if let next, next.kind == .name {
                        stack[top].currentName = next.text
                        stack[top].valueGiven = false
                        variables[next.text] = VariableDefinition(
                            name: next.text, typeName: "", isRequired: false, range: next.range
                        )
                        index += 1
                    }
                case "!":
                    if let name = stack[top].currentName, var definition = variables[name] {
                        definition.isRequired = true
                        variables[name] = definition
                    }
                case "=":
                    stack[top].inDefault = true
                case ")":
                    stack.removeLast()
                default:
                    break
                }
            case .string, .blockString, .number:
                break
            default:
                break
            }
        }

        mutating func finishPendingField(on top: Int) {
            guard stack.indices.contains(top), let field = stack[top].pendingField else {
                if stack.indices.contains(top) {
                    stack[top].pendingField = nil
                    stack[top].pendingFieldToken = nil
                    stack[top].pendingHadArguments = false
                }
                return
            }
            if !stack[top].pendingHadArguments {
                let missing = field.arguments.filter { $0.isRequired }
                if !missing.isEmpty, let token = stack[top].pendingFieldToken {
                    for argument in missing {
                        issues.append(GraphQLIssue(
                            message: "Field \(field.name) is missing required argument \(argument.name).",
                            range: token.range,
                            code: "graphql.missingArgument"
                        ))
                    }
                }
            }
            stack[top].pendingField = nil
            stack[top].pendingFieldToken = nil
            stack[top].pendingHadArguments = false
        }

        mutating func finishOpenFields() {
            for index in stack.indices where stack[index].kind == .selection {
                finishPendingField(on: index)
            }
            if let frame = stack.last, frame.kind == .arguments {
                checkRequiredArguments(frame)
            }
        }

        mutating func checkRequiredArguments(_ frame: Frame) {
            guard let field = frame.field else { return }
            for argument in field.arguments where argument.isRequired && !frame.used.contains(argument.name) {
                issues.append(GraphQLIssue(
                    message: "Field \(field.name) is missing required argument \(argument.name).",
                    range: frame.argumentRange ?? 0..<0,
                    code: "graphql.missingArgument"
                ))
            }
        }

        mutating func finishPendingArgument(on top: Int) {
            stack[top].currentName = nil
            stack[top].currentType = nil
            stack[top].valueGiven = false
        }

        mutating func markValueGiven() {
            guard !stack.isEmpty else { return }
            let top = stack.count - 1
            switch stack[top].kind {
            case .arguments, .objectValue:
                stack[top].valueGiven = true
            default:
                break
            }
        }

        func expectedType(for name: String, frame: Frame) -> GraphQLTypeRef? {
            switch frame.kind {
            case .objectValue:
                guard let typeName = frame.typeName else { return nil }
                return schema.types[typeName]?.inputFields.first { $0.name == name }?.type
            case .arguments:
                return frame.field?.arguments.first { $0.name == name }?.type
            default:
                return nil
            }
        }

        mutating func checkVariableUse(name: String, expected: GraphQLTypeRef?, range: Range<Int>) {
            guard let expected, let definition = variables[name], !definition.typeName.isEmpty else { return }
            if definition.typeName != expected.name {
                issues.append(GraphQLIssue(
                    message: "Variable $\(name) is \(definition.typeName), but \(expected.display) is required.",
                    range: range,
                    code: "graphql.variableType"
                ))
            }
        }

        mutating func checkJSONVariables(from start: Int) {
            let json = jsonObject(from: start)
            for (name, definition) in variables where !definition.typeName.isEmpty {
                guard let value = json[name] else {
                    if definition.isRequired {
                        issues.append(GraphQLIssue(
                            message: "Variable $\(name) is required.",
                            range: definition.range,
                            code: "graphql.variableType"
                        ))
                    }
                    continue
                }
                if !valueMatches(value, typeName: definition.typeName) {
                    issues.append(GraphQLIssue(
                        message: "Variable $\(name) should be \(definition.typeName).",
                        range: definition.range,
                        code: "graphql.variableType"
                    ))
                }
            }
        }

        func jsonObject(from start: Int) -> [String: JSONValue] {
            var object: [String: JSONValue] = [:]
            var index = start
            var depth = 0
            var currentKey: String?
            while index < tokens.count {
                let token = tokens[index]
                if token.isPunctuator("{") || token.isPunctuator("[") {
                    depth += 1
                } else if token.isPunctuator("}") || token.isPunctuator("]") {
                    depth -= 1
                    if depth <= 0 { break }
                } else if depth == 1, token.kind == .string || token.kind == .name {
                    if index + 1 < tokens.count, tokens[index + 1].isPunctuator(":") {
                        currentKey = token.text
                        index += 1
                    }
                } else if depth == 1, let currentKey {
                    object[currentKey] = jsonValue(token)
                }
                index += 1
            }
            return object
        }

        func jsonValue(_ token: GraphQLToken) -> JSONValue {
            switch token.kind {
            case .string, .blockString:
                return .string(token.text)
            case .number:
                return token.text.contains(".") ? .float : .int
            case .name:
                switch token.text {
                case "true", "false": return .bool
                case "null": return .null
                default: return .other
                }
            default:
                return .other
            }
        }

        func valueMatches(_ value: JSONValue, typeName: String) -> Bool {
            switch typeName {
            case "String":
                if case .string = value { return true }
                return false
            case "ID":
                if case .string = value { return true }
                return value == .int
            case "Int":
                return value == .int
            case "Float":
                return value == .int || value == .float
            case "Boolean":
                return value == .bool
            default:
                if schema.types[typeName]?.kind == .enumeration {
                    if case .string(let name) = value {
                        return schema.types[typeName]?.enumValues.contains { $0.name == name } ?? true
                    }
                    return false
                }
                return true
            }
        }
    }

    private enum JSONValue: Equatable {
        case string(String)
        case int
        case float
        case bool
        case null
        case other
    }
}

/// GraphQL diagnostics for `.http` files that name a `###@scheme:`. Silent while the schema is
/// still loading. GraphQL inside a JSON `"query"` string is out of scope.
final class HTTPGraphQLDiagnosticProvider: DiagnosticProvider, @unchecked Sendable {
    typealias GlobalsSource = @Sendable () -> [String: String]

    let name = "GraphQL"

    private let lock = NSLock()
    private var store: GraphQLSchemaStore?
    private var globalsSource: GlobalsSource = { [:] }

    func configure(store: GraphQLSchemaStore?, globals: @escaping GlobalsSource) {
        lock.lock()
        self.store = store
        globalsSource = globals
        lock.unlock()
    }

    private func snapshot() -> (GraphQLSchemaStore?, [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        return (store, globalsSource())
    }

    func diagnostics(for document: Document) async -> [Diagnostic] {
        guard document.languageIdentifier == "http" else { return [] }
        let text = document.httpText
        guard !text.isEmpty, text.utf16.count <= HTTPCompletion.maximumTextLength else { return [] }
        let (store, globals) = snapshot()
        guard let store else { return [] }
        let lineStarts = Self.lineStarts(text)
        var diagnostics: [Diagnostic] = []
        for body in HTTPCompletion.graphQLBodies(in: text) {
            guard let directive = HTTPGraphQLDirective.directive(in: text, caretUTF16: body.start),
                  case .success(let request) = GraphQLSchemaResolver.resolve(
                    directive, in: text, fileURL: document.url, globals: globals
                  ),
                  let schema = await store.schema(for: request) else {
                continue
            }
            for issue in GraphQLDiagnostics.diagnose(document: body.text, schema: schema) {
                let start = body.start + issue.range.lowerBound
                let end = body.start + max(issue.range.upperBound, issue.range.lowerBound)
                diagnostics.append(Diagnostic(
                    severity: .error,
                    message: issue.message,
                    range: TextRange(
                        start: Self.position(start, lineStarts),
                        end: Self.position(end, lineStarts)
                    ),
                    source: name,
                    code: issue.code
                ))
            }
        }
        return diagnostics
    }

    static func lineStarts(_ text: String) -> [Int] {
        var starts = [0]
        var offset = 0
        for unit in text.utf16 {
            offset += 1
            if unit == 10 { starts.append(offset) }
        }
        return starts
    }

    static func position(_ offset: Int, _ starts: [Int]) -> TextPosition {
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle + 1 } else { high = middle }
        }
        let line = max(0, low - 1)
        return TextPosition(line: line, column: offset - starts[line], utf16Offset: offset)
    }
}
