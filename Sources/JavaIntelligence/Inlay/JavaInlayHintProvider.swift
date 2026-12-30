import EditorIntelligence
import Foundation

/// Which hints ``JavaInlayHintProvider`` produces.
public struct JavaInlayHintOptions: Sendable, Equatable {
    /// `foo(count: 3)`: the name of the parameter an argument is passed to.
    public var parameterNames: Bool
    /// `var items`: ` : List<String>` after a `var` local or loop variable whose type isn't written.
    public var variableTypes: Bool
    /// `(a, b) -> …`: the types of implicitly typed lambda parameters.
    public var lambdaParameterTypes: Bool
    public var methodChainTypes: Bool
    public var excludedSymbols: [String]
    /// `f(n → long)`: the boxing, unboxing or primitive widening javac applies to an argument.
    public var implicitConversions: Bool

    public init(
        parameterNames: Bool = true, variableTypes: Bool = false, lambdaParameterTypes: Bool = false,
        methodChainTypes: Bool = false, excludedSymbols: [String] = [], implicitConversions: Bool = false
    ) {
        self.implicitConversions = implicitConversions
        self.parameterNames = parameterNames
        self.variableTypes = variableTypes
        self.lambdaParameterTypes = lambdaParameterTypes
        self.methodChainTypes = methodChainTypes
        self.excludedSymbols = excludedSymbols
    }

    /// Whether any kind of hint is on.
    public var isAnyEnabled: Bool {
        parameterNames || variableTypes || lambdaParameterTypes || methodChainTypes || implicitConversions
    }
}

/// Inlay hints for Java: parameter names at call sites (`foo(count: 3, name: "x")`, shown before the
/// arguments where the name adds information) and, when asked for, the types of `var` locals,
/// `for (var …)` variables, `try (var …)` resources, `var` components of record patterns and implicit
/// lambda parameters.
///
/// A parameter hint is only produced when the call binds to exactly one declaration with named
/// parameters (class-file stubs without debug info have none), so an overload guess never mislabels
/// an argument. A type hint needs the initializer (or the lambda's target) to type; one that can't
/// be typed, and one whose type the code already says (`new Foo()`, a cast, a literal), get none.
/// Work per request is capped.
public actor JavaInlayHintProvider: InlayHintProviding {
    /// Most calls resolved for one request.
    static let maxCalls = 80
    /// Most declarations typed for one request.
    static let maxTypedDeclarations = 60

    private let index: JavaIndex
    private let indexPaths: JavaIndexPaths
    private let documentParseCache: JavaDocumentParseCache?
    private weak var largeStubTree: JavaSyntaxTree?
    private var largeFileStubs: JavaSourceFileStubs?
    private var classpathModel: JavaGradleProjectModel?
    private var classpathPaths: JavaIndexPaths?
    private var openBuffer: (@Sendable (URL) async -> String?)?
    private var options = JavaInlayHintOptions()
    private var optionsSource: (@Sendable () -> JavaInlayHintOptions)?

    public init(index: JavaIndex, indexPaths: JavaIndexPaths, documentParseCache: JavaDocumentParseCache? = nil) {
        self.index = index
        self.indexPaths = indexPaths
        self.documentParseCache = documentParseCache
    }

    public func setSourceSetClasspath(_ model: JavaGradleProjectModel?, indexPaths: JavaIndexPaths) {
        classpathModel = model
        classpathPaths = model == nil ? nil : indexPaths
    }

    /// Fixed options for every request (the default is parameter names only).
    public func setOptions(_ options: JavaInlayHintOptions) {
        self.options = options
    }

    /// Asks `source` for the options at the start of every request, so a host's settings apply
    /// without being pushed.
    public func setOptionsSource(_ source: (@Sendable () -> JavaInlayHintOptions)?) {
        optionsSource = source
    }

    public func setOpenBufferLookup(_ lookup: (@Sendable (URL) async -> String?)?) {
        openBuffer = lookup
    }

    public func inlayHints(for document: Document, in range: EditorIntelligence.TextRange) async -> [InlayHint] {
        guard document.languageIdentifier == "java" else { return [] }
        let options = optionsSource?() ?? self.options
        guard options.isAnyEnabled else { return [] }
        let document = JavaNavigationText.materialized(document)
        let source = JavaNavigationText.fullText(of: document)
        guard !source.isEmpty, !Task.isCancelled, range.start.utf16Offset <= range.end.utf16Offset else { return [] }
        let lower = JavaNavigationText.utf8ByteOffset(forUTF16Offset: range.start.utf16Offset, in: source)
        let upper = JavaNavigationText.utf8ByteOffset(forUTF16Offset: range.end.utf16Offset, in: source)
        let lookup = openBuffer
        let url = document.url
        let index = self.index
        let cacheRoot = indexPaths.root
        var scope: Set<String>?
        if let url, let classpathModel, let classpathPaths {
            scope = classpathModel.visibleShardPaths(forFile: url, paths: classpathPaths)
        }
        let generation = await index.generation
        guard !Task.isCancelled, let parsed = await parse(document, source: source) else { return [] }
        let work = { () async -> [InlayHint] in
            await JavaInlayHints.compute(
                source: source, tree: parsed.tree, fileStubs: parsed.stubs,
                fileURL: url, bytes: lower..<max(upper, lower), options: options,
                index: index, cacheRoot: cacheRoot, openBuffer: lookup
            )
        }
        let hints = await JavaIndex.$queryScope.withValue(scope) {
            await JavaMemberLookup.$sourceTextProvider.withValue(lookup) { await work() }
        }
        guard !Task.isCancelled, await index.generation == generation else { return [] }
        return hints.filter { range.start.utf16Offset...range.end.utf16Offset ~= $0.utf16Offset }
    }

    /// ⌘-click on the class name of a type hint: the declaration, when the class is one of the project's own.
    /// A class from the JDK or a library has no source to open, so the click does nothing.
    public func activateInlayHintPart(_ part: InlayHintLabelPart, of hint: InlayHint, in document: Document) async -> InlayHintActivation {
        guard hint.providerID == "java", case .token(let token) = part.target,
              let text = String(data: token, encoding: .utf8), text.hasPrefix(JavaInlayHints.typeLinkPrefix) else { return .unhandled }
        let name = String(text.dropFirst(JavaInlayHints.typeLinkPrefix.count))
        guard let stub = await index.classStub(qualifiedName: name), case .source(let url, let nameRange) = stub.origin else { return .unhandled }
        let source: String
        if let open = await openBuffer?(url) {
            source = open
        } else if let contents = try? String(contentsOf: url, encoding: .utf8) {
            source = contents
        } else {
            return .unhandled
        }
        guard nameRange.lowerBound <= nameRange.upperBound, nameRange.upperBound <= source.utf8.count else { return .unhandled }
        let start = JavaNavigationText.position(utf16Offset: JavaNavigationText.utf16Offset(forByte: nameRange.lowerBound, in: source), in: source)
        let end = JavaNavigationText.position(utf16Offset: JavaNavigationText.utf16Offset(forByte: nameRange.upperBound, in: source), in: source)
        return .open(
            uri: url.absoluteString,
            range: LSPRange(
                start: LSPPosition(line: start.line, character: start.column),
                end: LSPPosition(line: end.line, character: end.column)
            )
        )
    }

    private func parse(_ document: Document, source: String) async -> (tree: JavaSyntaxTree, stubs: JavaSourceFileStubs)? {
        // Overlay and inspections already use this cache. Large files that the text-keyed memo
        // declines can share that tree. The provider keeps stubs for one tree without retaining it.
        if source.utf8.count > JavaParseMemo.maximumEntryBytes, let documentParseCache, let url = document.url,
           let tree = await documentParseCache.tree(for: document) {
            guard !Task.isCancelled else { return nil }
            if largeStubTree === tree, let largeFileStubs { return (tree, largeFileStubs) }
            let stubs = JavaParseMemo.shared.buildStubs(of: tree, url: url)
            largeStubTree = tree
            largeFileStubs = stubs
            return (tree, stubs)
        }
        guard !Task.isCancelled else { return nil }
        return JavaParseMemo.shared.parsed(source: source, url: document.url)
    }
}

/// Viewport-scoped resolution on a read-only syntax snapshot.
enum JavaInlayHints {
    static func compute(
        source: String, tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs,
        fileURL: URL?, bytes: Range<Int>, options: JavaInlayHintOptions,
        index: JavaIndex, cacheRoot: URL, openBuffer: (@Sendable (URL) async -> String?)?
    ) async -> [InlayHint] {
        guard !Task.isCancelled else { return [] }
        var hints: [InlayHint] = []
        if options.parameterNames || options.methodChainTypes || options.implicitConversions {
            var calls: [SyntaxNode] = []
            collectCalls(tree.rootNode, within: bytes, into: &calls)
            for call in calls.prefix(JavaInlayHintProvider.maxCalls) {
                if Task.isCancelled { return [] }
                if options.parameterNames || options.implicitConversions {
                    hints.append(contentsOf: await self.hints(
                        for: call, source: source, tree: tree, fileStubs: fileStubs, url: fileURL,
                        index: index, cacheRoot: cacheRoot, openBuffer: openBuffer,
                        exclusions: options.excludedSymbols, names: options.parameterNames, conversions: options.implicitConversions
                    ))
                }
                if options.methodChainTypes, let hint = await chainHint(
                    for: call, source: source, tree: tree, stubs: fileStubs, url: fileURL,
                    index: index, cacheRoot: cacheRoot, openBuffer: openBuffer
                ) {
                    hints.append(hint)
                }
            }
        }
        if options.variableTypes {
            hints.append(contentsOf: await recordPatternHints(
                source: source, tree: tree, fileStubs: fileStubs, url: fileURL, bytes: bytes,
                index: index, cacheRoot: cacheRoot, openBuffer: openBuffer
            ))
        }
        if options.variableTypes || options.lambdaParameterTypes {
            hints.append(contentsOf: await typeHints(
                source: source, tree: tree, fileStubs: fileStubs, url: fileURL, bytes: bytes, options: options,
                index: index, cacheRoot: cacheRoot, openBuffer: openBuffer
            ))
        }
        return hints
    }

    private static func collectCalls(_ root: SyntaxNode, within bytes: Range<Int>, into calls: inout [SyntaxNode]) {
        var stack = [root]
        while let node = stack.popLast(), calls.count < JavaInlayHintProvider.maxCalls, !Task.isCancelled {
            guard node.endByte >= bytes.lowerBound, node.startByte <= bytes.upperBound else { continue }
            if node.type == "method_invocation" || node.type == "object_creation_expression" {
                calls.append(node)
            }
            for index in (0..<node.namedChildCount).reversed() {
                if let child = node.namedChild(at: index) { stack.append(child) }
            }
        }
    }

    private static func hints(
        for call: SyntaxNode, source: String, tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs, url: URL?,
        index: JavaIndex, cacheRoot: URL, openBuffer: (@Sendable (URL) async -> String?)?, exclusions: [String],
        names: Bool, conversions: Bool
    ) async -> [InlayHint] {
        guard let arguments = call.child(byFieldName: "arguments") else { return [] }
        let argumentNodes = arguments.namedChildren.filter { !$0.isComment }
        guard !argumentNodes.isEmpty else { return [] }
        let nameByte: Int
        var typeNode: SyntaxNode?
        if call.type == "method_invocation" {
            guard let name = call.child(byFieldName: "name") else { return [] }
            nameByte = name.startByte
        } else {
            guard let type = call.child(byFieldName: "type") else { return [] }
            typeNode = type.type == "generic_type" ? (type.namedChild(at: 0) ?? type) : type
            nameByte = type.startByte
        }
        let session = JavaNavigationSession(
            source: source, fileURL: url, tree: tree, byteOffset: nameByte, fileStubs: fileStubs,
            index: index, jdkHome: nil, cacheRoot: cacheRoot, openBuffer: openBuffer,
            decompile: JavaDecompileGate(policy: .denied)
        )
        var candidates: [(method: JavaMethodStub, owner: String)]
        if let typeNode {
            let symbols = await session.resolveSymbols(.constructor(type: typeNode, argumentCount: argumentNodes.count))
            candidates = symbols.compactMap { symbol in
                if case .method(let stub, let declaringClass) = symbol { return (stub, declaringClass) }
                return nil
            }
            // A symbol that is not a constructor (a type with no declared constructor) is not a binding.
            guard candidates.count == symbols.count else { return [] }
        } else {
            candidates = await session.methodCallTargets(call).map { ($0.method, $0.declaringClass) }
        }
        if candidates.count > 1 {
            // Several declarations of that name and arity: the arguments' types choose, as javac does.
            guard let chosen = await overloadChosenByArguments(
                candidates.map(\.method), arguments: argumentNodes, call: call, tree: tree, session: session, index: index
            ), let match = candidates.first(where: { $0.method == chosen }) else { return [] }
            candidates = [match]
        }
        guard candidates.count == 1 else { return [] }
        let method = candidates[0].method
        let owner = candidates[0].owner
        let symbol = owner + "." + method.name
        guard !exclusions.contains(where: { matchesExclusion($0, symbol: symbol) }) else { return [] }
        var result = names ? hints(arguments: argumentNodes, method: method, source: source, symbol: symbol) : []
        if conversions {
            result += await conversionHints(
                arguments: argumentNodes, method: method, call: call, tree: tree, source: source, symbol: symbol,
                session: session, index: index
            )
        }
        return result
    }

    /// `→ long` after an argument javac converts to its parameter's type: boxing (`→ Integer`), unboxing
    /// and primitive widening (`→ int`, `→ long`). Reference widening is not a conversion worth a chip.
    /// Fixed parameters only; the elements of a variable-arity tail are left alone.
    private static func conversionHints(
        arguments: [SyntaxNode], method: JavaMethodStub, call: SyntaxNode, tree: JavaSyntaxTree, source: String, symbol: String,
        session: JavaNavigationSession, index: JavaIndex
    ) async -> [InlayHint] {
        let fixed = method.parameters.count - (method.modifiers.contains(.varargs) ? 1 : 0)
        let candidates = arguments.prefix(fixed).enumerated().filter {
            !["lambda_expression", "method_reference", "null_literal"].contains($0.element.type)
        }
        guard !candidates.isEmpty else { return [] }
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            tree.visibleLocals(atByteOffset: call.startByte), context: session.context, index: index
        )
        let assignability = JavaAssignability(index: index, context: session.context)
        var hints: [InlayHint] = []
        for (position, argument) in candidates {
            if Task.isCancelled { return [] }
            guard let typed = await JavaExpressionTyper.typed(argument, locals: locals, context: session.context, index: index) else { continue }
            let parameter = await assignability.resolve(method.parameters[position].type)
            guard let label = conversionLabel(from: typed.type, to: parameter) else { continue }
            hints.append(InlayHint(
                utf16Offset: JavaNavigationText.utf16Offset(forByte: argument.endByte, in: source),
                label: label, kind: .other, providerID: "java", symbol: symbol, tooltip: "Implicit conversion applied by javac",
                affinity: .afterInsertion, paddingLeft: true
            ))
        }
        return hints
    }

    /// The chip for converting `argument` to `parameter` (JLS 5.3), or nil when none applies.
    static func conversionLabel(from argument: JavaTypeRef, to parameter: JavaTypeRef) -> String? {
        switch (argument, parameter) {
        case (.primitive(let from), .primitive(let to)):
            return from == to ? nil : "→ \(to.rawValue)"
        case (.primitive, .classType):
            // Boxing, then possibly widening to `Number`, `Object`, ...: the box is what the value becomes.
            return "→ \(JavaExpressionTyper.boxed(argument).simpleDisplayName)"
        case (.classType(let name, _, _), .primitive(let to)):
            for candidate in JavaPrimitive.allCases where JavaExpressionTyper.boxed(.primitive(candidate)).erasedQualifiedName == name {
                return "→ \(to.rawValue)"
            }
            return nil
        default:
            return nil
        }
    }

    /// The one overload javac would bind the call to, or nil when that cannot be said for certain:
    /// an argument that is a lambda or method reference (its type depends on the choice), one that
    /// does not type (`null` aside), no overload applicable, or several equally specific.
    private static func overloadChosenByArguments(
        _ candidates: [JavaMethodStub], arguments: [SyntaxNode], call: SyntaxNode, tree: JavaSyntaxTree,
        session: JavaNavigationSession, index: JavaIndex
    ) async -> JavaMethodStub? {
        guard !arguments.contains(where: { $0.type == "lambda_expression" || $0.type == "method_reference" }) else { return nil }
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            tree.visibleLocals(atByteOffset: call.startByte), context: session.context, index: index
        )
        var types: [JavaTypeRef?] = []
        for argument in arguments {
            // `null` has no type of its own: it fits every reference parameter and no primitive one,
            // which is what a nil argument type means to `applicableOverloads`.
            if argument.type == "null_literal" {
                types.append(nil)
                continue
            }
            guard let typed = await JavaExpressionTyper.typedForApplicability(argument, locals: locals, context: session.context, index: index) else {
                return nil
            }
            types.append(typed.type)
        }
        guard let applicable = await JavaExpressionTyper.applicableOverloads(
            candidates, argumentTypes: types, context: session.context, index: index
        ), applicable.count == 1 else { return nil }
        return applicable[0]
    }

    /// The hints for `arguments` bound to `method`'s parameters. Varargs, unnamed parameters and
    /// arguments that already say what they are get none.
    static func matchesExclusion(_ pattern: String, symbol: String) -> Bool {
        guard !pattern.isEmpty else { return false }
        let expression = pattern.components(separatedBy: "*").map(NSRegularExpression.escapedPattern(for:)).joined(separator: ".*")
        return symbol.range(of: #"\A"# + expression + #"\z"#, options: .regularExpression) != nil
    }

    static func hints(arguments: [SyntaxNode], method: JavaMethodStub, source: String, symbol: String? = nil) -> [InlayHint] {
        let parameters = method.parameters
        guard !parameters.isEmpty, parameters.allSatisfy({ $0.name?.isEmpty == false }) else { return [] }
        if arguments.count == 1, isObviousSingleArgument(method) { return [] }
        let isVarargs = method.modifiers.contains(.varargs)
        var hints: [InlayHint] = []
        for (position, argument) in arguments.enumerated() {
            if position >= parameters.count { break }
            if isVarargs && position >= parameters.count - 1 { break }
            guard let name = parameters[position].name,
                  name.range(of: #"^arg[0-9]+$"#, options: .regularExpression) == nil,
                  shouldHint(argument, parameterName: name) else { continue }
            hints.append(InlayHint(
                utf16Offset: JavaNavigationText.utf16Offset(forByte: argument.startByte, in: source),
                label: "\(name):", providerID: "java", symbol: symbol, affinity: .afterInsertion
            ))
        }
        return hints
    }

    /// Lambdas and method references read fine; a plain name equal to the parameter says it already.
    static func shouldHint(_ argument: SyntaxNode, parameterName: String) -> Bool {
        switch argument.type {
        case "lambda_expression", "method_reference":
            return false
        case "identifier":
            return argument.text != parameterName
        case "field_access":
            return argument.child(byFieldName: "field")?.text != parameterName
        default:
            return true
        }
    }

    /// `setName("x")`, `add(x)`, `of(1)`: one argument whose meaning the method name already gives.
    private static func isObviousSingleArgument(_ method: JavaMethodStub) -> Bool {
        let name = method.name
        for prefix in ["set", "with", "add", "is", "has"] where name.hasPrefix(prefix) { return true }
        return ["of", "valueOf", "println", "print", "append", "get", "put", "remove", "contains", "equals", "compare", "asList"].contains(name)
    }

    private static func chainHint(
        for call: SyntaxNode, source: String, tree: JavaSyntaxTree, stubs: JavaSourceFileStubs,
        url: URL?, index: JavaIndex, cacheRoot: URL, openBuffer: (@Sendable (URL) async -> String?)?
    ) async -> InlayHint? {
        guard let parent = call.parent, parent.type == "method_invocation",
              parent.child(byFieldName: "object")?.byteRange == call.byteRange,
              let next = parent.child(byFieldName: "name"),
              source.utf8.dropFirst(call.endByte).prefix(next.startByte - call.endByte).contains(where: { $0 == 10 || $0 == 13 }),
              let receiver = call.child(byFieldName: "object"),
              receiver.type == "method_invocation" else { return nil }
        let session = JavaNavigationSession(
            source: source, fileURL: url, tree: tree, byteOffset: call.endByte, fileStubs: stubs,
            index: index, jdkHome: nil, cacheRoot: cacheRoot, openBuffer: openBuffer,
            decompile: JavaDecompileGate(policy: .denied)
        )
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            tree.visibleLocals(atByteOffset: call.endByte), context: session.context, index: index
        )
        return await session.withLiveStubs {
            guard let current = await JavaExpressionTyper.typed(call, locals: locals, context: session.context, index: index),
                  let previous = await JavaExpressionTyper.typed(receiver, locals: locals, context: session.context, index: index),
                  current.type != previous.type, isInformative(current.type) else { return nil }
            return typeHint(current.type, offset: JavaNavigationText.utf16Offset(forByte: call.endByte, in: source))
        }
    }

    private static func typeHint(_ type: JavaTypeRef, offset: Int) -> InlayHint {
        let full = ": " + JavaSignatureText.text(of: type)
        let label = full.count > 64 ? String(full.prefix(63)) + "…" : full
        // The class name at the head of the type leads to its declaration (resolved on the click).
        var parts: [InlayHintLabelPart] = []
        if case .classType(let qualifiedName, _, _) = type {
            let head = type.simpleDisplayName
            if !head.isEmpty, label.hasPrefix(": " + head) {
                parts.append(InlayHintLabelPart(
                    range: NSRange(location: 2, length: (head as NSString).length),
                    target: .token(Data((typeLinkPrefix + qualifiedName).utf8))
                ))
            }
        }
        return InlayHint(utf16Offset: offset, label: label, kind: .type, providerID: "java", tooltip: full, parts: parts)
    }

    static let typeLinkPrefix = "java.type:"


    // MARK: - Type hints

    /// A declaration whose type isn't written: where its name ends, and the byte offset whose locals
    /// include it.
    private struct TypeCandidate {
        let name: SyntaxNode
        let scopeOffset: Int
    }

    private static func typeHints(
        source: String, tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs, url: URL?, bytes: Range<Int>,
        options: JavaInlayHintOptions, index: JavaIndex, cacheRoot: URL, openBuffer: (@Sendable (URL) async -> String?)?
    ) async -> [InlayHint] {
        var candidates: [TypeCandidate] = []
        collectTypeCandidates(tree.rootNode, within: bytes, options: options, into: &candidates)
        var hints: [InlayHint] = []
        // Candidates in one block share a scope, so their `var` initializers are typed once.
        var resolvedByScope: [Int: [JavaLocalVariable]] = [:]
        for candidate in candidates.prefix(JavaInlayHintProvider.maxTypedDeclarations) {
            if Task.isCancelled { return [] }
            let resolved: [JavaLocalVariable]
            if let cached = resolvedByScope[candidate.scopeOffset] {
                resolved = cached
            } else {
                let session = JavaNavigationSession(
                    source: source, fileURL: url, tree: tree, byteOffset: candidate.scopeOffset, fileStubs: fileStubs,
                    index: index, jdkHome: nil, cacheRoot: cacheRoot, openBuffer: openBuffer,
                    decompile: JavaDecompileGate(policy: .denied)
                )
                resolved = await JavaExpressionTyper.resolvingVarLocals(
                    tree.visibleLocals(atByteOffset: candidate.scopeOffset),
                    context: session.context, index: index
                )
                resolvedByScope[candidate.scopeOffset] = resolved
            }
            guard let local = resolved.first(where: { $0.name == candidate.name.text }),
                  !local.isVarDeclaration, local.lambdaOrigin == nil, isInformative(local.type) else { continue }
            hints.append(typeHint(local.type, offset: JavaNavigationText.utf16Offset(forByte: candidate.name.endByte, in: source)))
        }
        return hints
    }

    // MARK: - Record patterns

    /// A `var` component of a record pattern and the record pattern that declares it.
    private struct RecordPatternVariable {
        let pattern: SyntaxNode
        let typeName: SyntaxNode
        let componentIndex: Int
        let name: SyntaxNode
    }

    /// `if (o instanceof Box(var items, var count))`: each `var` takes the type of the record's
    /// component at its position. A generic record's component types are substituted with the type
    /// arguments the pattern writes (`Box<String>(var x)`) or, failing that, the ones its scrutinee
    /// has (`Box<String> b; b instanceof Box(var x)`); a raw or unknown scrutinee gets no hint.
    private static func recordPatternHints(
        source: String, tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs, url: URL?, bytes: Range<Int>,
        index: JavaIndex, cacheRoot: URL, openBuffer: (@Sendable (URL) async -> String?)?
    ) async -> [InlayHint] {
        var variables: [RecordPatternVariable] = []
        collectRecordPatternVariables(tree.rootNode, within: bytes, into: &variables)
        var hints: [InlayHint] = []
        let components = RecordPatternComponents(
            source: source, tree: tree, fileStubs: fileStubs, url: url, index: index, cacheRoot: cacheRoot, openBuffer: openBuffer
        )
        for variable in variables.prefix(JavaInlayHintProvider.maxTypedDeclarations) {
            if Task.isCancelled { return [] }
            guard let types = await components.types(of: variable.pattern, typeName: variable.typeName),
                  types.indices.contains(variable.componentIndex) else { continue }
            let type = types[variable.componentIndex]
            guard isInformative(type) else { continue }
            hints.append(typeHint(type, offset: JavaNavigationText.utf16Offset(forByte: variable.name.endByte, in: source)))
        }
        return hints
    }

    /// The component types of record patterns, memoized by pattern: a nested pattern reads its
    /// parent's component as its scrutinee type.
    private final class RecordPatternComponents {
        private let source: String
        private let tree: JavaSyntaxTree
        private let fileStubs: JavaSourceFileStubs
        private let url: URL?
        private let index: JavaIndex
        private let cacheRoot: URL
        private let openBuffer: (@Sendable (URL) async -> String?)?
        private var resolved: [Int: Resolved?] = [:]

        private struct Resolved {
            let componentTypes: [JavaTypeRef]
        }

        init(
            source: String, tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs, url: URL?, index: JavaIndex,
            cacheRoot: URL, openBuffer: (@Sendable (URL) async -> String?)?
        ) {
            self.source = source
            self.tree = tree
            self.fileStubs = fileStubs
            self.url = url
            self.index = index
            self.cacheRoot = cacheRoot
            self.openBuffer = openBuffer
        }

        func types(of pattern: SyntaxNode, typeName: SyntaxNode) async -> [JavaTypeRef]? {
            await resolve(pattern, typeName: typeName)?.componentTypes
        }

        private func session(at byteOffset: Int) -> JavaNavigationSession {
            JavaNavigationSession(
                source: source, fileURL: url, tree: tree, byteOffset: byteOffset, fileStubs: fileStubs,
                index: index, jdkHome: nil, cacheRoot: cacheRoot, openBuffer: openBuffer,
                decompile: JavaDecompileGate(policy: .denied)
            )
        }

        private func resolve(_ pattern: SyntaxNode, typeName: SyntaxNode) async -> Resolved? {
            if let cached = resolved[pattern.startByte] { return cached }
            let result = await compute(pattern, typeName: typeName)
            resolved[pattern.startByte] = .some(result)
            return result
        }

        private func compute(_ pattern: SyntaxNode, typeName: SyntaxNode) async -> Resolved? {
            let session = session(at: pattern.startByte)
            let symbols = await session.resolveSymbols(.type(typeName))
            guard symbols.count == 1, case .type(let stub) = symbols[0], stub.kind == .recordKind else { return nil }
            // A record's instance fields are its components, in declaration order.
            let fields = stub.fields.filter { !$0.modifiers.contains(.staticFlag) }
            guard !stub.typeParameters.isEmpty else { return Resolved(componentTypes: fields.map(\.type)) }
            guard let arguments = await typeArguments(of: pattern, stub: stub, session: session),
                  arguments.count == stub.typeParameters.count else { return nil }
            var map: [String: JavaTypeRef] = [:]
            for (parameter, argument) in zip(stub.typeParameters, arguments) { map[parameter.name] = argument }
            return Resolved(componentTypes: fields.map { JavaTypeSystem.substitute($0.type, using: map) })
        }

        /// The record's type arguments: the ones the pattern writes, else its scrutinee's. Wildcards
        /// would need capture conversion, so they give none.
        private func typeArguments(of pattern: SyntaxNode, stub: JavaClassStub, session: JavaNavigationSession) async -> [JavaTypeRef]? {
            if let typeNode = pattern.namedChild(at: 0), typeNode.type == "generic_type" {
                guard case let written = JavaTypeNodeConverter.convert(typeNode),
                      let arguments = Self.plainArguments(written) else { return nil }
                var resolvedArguments: [JavaTypeRef] = []
                for argument in arguments {
                    resolvedArguments.append(await JavaTypeResolver.resolve(argument, context: session.context, index: index))
                }
                return resolvedArguments
            }
            guard let scrutinee = await scrutineeType(of: pattern),
                  Self.names(scrutinee, stub: stub) else { return nil }
            return Self.plainArguments(scrutinee)
        }

        private static func plainArguments(_ type: JavaTypeRef) -> [JavaTypeRef]? {
            let arguments: [JavaTypeArgument]
            switch type {
            case .classType(_, let list, _), .unresolved(_, let list): arguments = list
            default: return nil
            }
            guard !arguments.isEmpty else { return nil }
            var plain: [JavaTypeRef] = []
            for argument in arguments {
                guard case .type(let type) = argument else { return nil }
                plain.append(type)
            }
            return plain
        }

        /// Whether `type` is the record itself. A component type read from another file is written
        /// as a simple name there, so that is compared too.
        private static func names(_ type: JavaTypeRef, stub: JavaClassStub) -> Bool {
            switch type {
            case .classType(let name, _, _): return name == stub.qualifiedName
            case .unresolved(let name, _): return name == stub.simpleName
            default: return false
            }
        }

        /// What the pattern is matched against: the operand of `instanceof`, the selector of the
        /// `switch` whose label holds it, or the component of the record pattern it is nested in.
        private func scrutineeType(of pattern: SyntaxNode) async -> JavaTypeRef? {
            var node = pattern
            while let parent = node.parent, parent.type == "pattern" { node = parent }
            guard let parent = node.parent else { return nil }
            switch parent.type {
            case "record_pattern_body", "record_pattern_component":
                // A nested pattern sits in the body directly or under a component node.
                let body = parent.type == "record_pattern_body" ? parent : parent.parent
                guard let body, body.type == "record_pattern_body", let outer = body.parent,
                      outer.type == "record_pattern", let outerName = Self.typeName(of: outer),
                      let position = body.namedChildren.firstIndex(where: { $0.startByte == parent.startByte || $0.startByte == node.startByte }),
                      let parentComponents = await types(of: outer, typeName: outerName),
                      parentComponents.indices.contains(position) else { return nil }
                return parentComponents[position]
            case "instanceof_expression":
                guard let operand = parent.namedChild(at: 0), operand.startByte != node.startByte else { return nil }
                return await typeOfExpression(operand)
            default:
                var current: SyntaxNode? = parent
                while let candidate = current, candidate.type != "switch_expression", candidate.type != "switch_statement" {
                    current = candidate.parent
                }
                guard let switchNode = current, let condition = switchNode.child(byFieldName: "condition") else { return nil }
                let selector = condition.type == "parenthesized_expression" ? (condition.namedChild(at: 0) ?? condition) : condition
                return await typeOfExpression(selector)
            }
        }

        private func typeOfExpression(_ node: SyntaxNode) async -> JavaTypeRef? {
            let session = session(at: node.startByte)
            let locals = await JavaExpressionTyper.resolvingVarLocals(
                tree.visibleLocals(atByteOffset: node.startByte), context: session.context, index: index
            )
            return await JavaExpressionTyper.typed(node, locals: locals, context: session.context, index: index)?.type
        }

        static func typeName(of pattern: SyntaxNode) -> SyntaxNode? {
            JavaInlayHints.recordPatternTypeName(pattern)
        }
    }

    /// `Box`, `pkg.Box` (its last identifier) or `Box<String>` (the generic's own name).
    fileprivate static func recordPatternTypeName(_ pattern: SyntaxNode) -> SyntaxNode? {
        guard var typeName = pattern.namedChild(at: 0) else { return nil }
        if typeName.type == "generic_type", let inner = typeName.namedChild(at: 0) { typeName = inner }
        if typeName.type == "scoped_type_identifier" || typeName.type == "scoped_identifier",
           let last = typeName.namedChildren.last { typeName = last }
        return typeName.type == "identifier" || typeName.type == "type_identifier" ? typeName : nil
    }

    private static func collectRecordPatternVariables(
        _ root: SyntaxNode, within bytes: Range<Int>, into variables: inout [RecordPatternVariable]
    ) {
        var stack = [root]
        while let node = stack.popLast(), variables.count < JavaInlayHintProvider.maxTypedDeclarations, !Task.isCancelled {
            guard node.endByte >= bytes.lowerBound, node.startByte <= bytes.upperBound else { continue }
            if node.type == "record_pattern",
               let body = node.namedChildren.first(where: { $0.type == "record_pattern_body" }),
               let typeName = recordPatternTypeName(node) {
                for (position, component) in body.namedChildren.enumerated() where component.type == "record_pattern_component" {
                    guard component.namedChildren.first?.text == "var",
                          let name = component.namedChildren.first(where: { $0.type == "identifier" }),
                          name.text != "_" else { continue }
                    variables.append(RecordPatternVariable(
                        pattern: node, typeName: typeName, componentIndex: position, name: name
                    ))
                }
            }
            for index in (0..<node.namedChildCount).reversed() {
                if let child = node.namedChild(at: index) { stack.append(child) }
            }
        }
    }

    /// `Object` is what a failed inference falls back to; a hint saying so would mislead.
    private static func isInformative(_ type: JavaTypeRef) -> Bool {
        if case .unresolved(let name, _) = type { return name != "Object" && name != "var" && !name.isEmpty }
        return type.simpleDisplayName != "Object"
    }

    private static func collectTypeCandidates(
        _ root: SyntaxNode, within bytes: Range<Int>, options: JavaInlayHintOptions, into candidates: inout [TypeCandidate]
    ) {
        var stack = [root]
        while let node = stack.popLast(), candidates.count < JavaInlayHintProvider.maxTypedDeclarations, !Task.isCancelled {
            guard node.endByte >= bytes.lowerBound, node.startByte <= bytes.upperBound else { continue }
            switch node.type {
            case "local_variable_declaration" where options.variableTypes:
                if node.child(byFieldName: "type")?.text == "var" {
                    let scope = scopeOffset(forDeclaration: node)
                    for declarator in node.namedChildren(ofType: "variable_declarator") {
                        guard let name = declarator.child(byFieldName: "name"),
                              let value = declarator.child(byFieldName: "value"), !typeIsObvious(from: value) else { continue }
                        candidates.append(TypeCandidate(name: name, scopeOffset: scope))
                    }
                }
            case "enhanced_for_statement" where options.variableTypes:
                if node.child(byFieldName: "type")?.text == "var",
                   let name = node.child(byFieldName: "name"), let body = node.child(byFieldName: "body") {
                    candidates.append(TypeCandidate(name: name, scopeOffset: body.startByte))
                }
            case "resource" where options.variableTypes:
                // `try (var lines = Files.lines(path))`: visible in the statement's body.
                if node.child(byFieldName: "type")?.text == "var",
                   let name = node.child(byFieldName: "name"),
                   let value = node.child(byFieldName: "value"), !typeIsObvious(from: value),
                   let statement = node.parent?.parent, statement.type == "try_with_resources_statement",
                   let body = statement.child(byFieldName: "body") {
                    candidates.append(TypeCandidate(name: name, scopeOffset: body.startByte))
                }
            case "lambda_expression" where options.lambdaParameterTypes:
                if let body = node.child(byFieldName: "body"), let parameters = node.child(byFieldName: "parameters") {
                    let names: [SyntaxNode]
                    if parameters.type == "inferred_parameters" {
                        names = parameters.namedChildren.filter { $0.type == "identifier" }
                    } else if parameters.type == "identifier" {
                        names = [parameters]
                    } else {
                        names = []
                    }
                    for name in names {
                        candidates.append(TypeCandidate(name: name, scopeOffset: body.startByte))
                    }
                }
            default:
                break
            }
            for index in (0..<node.namedChildCount).reversed() {
                if let child = node.namedChild(at: index) { stack.append(child) }
            }
        }
    }

    /// The offset whose locals include a `var` declared in `declaration`: the end of its block (so
    /// every `var` of the block is typed together), or just after the declaration where the variable
    /// belongs to a `for` header or a `switch` group.
    private static func scopeOffset(forDeclaration declaration: SyntaxNode) -> Int {
        if let parent = declaration.parent, parent.type == "block" || parent.type == "constructor_body" {
            return max(parent.endByte - 1, parent.startByte)
        }
        return declaration.endByte
    }

    /// The initializer already says the type: `new Foo<>()`, a cast, a literal, a factory on the named type.
    static func typeIsObvious(from value: SyntaxNode) -> Bool {
        switch value.type {
        case "object_creation_expression", "cast_expression", "array_creation_expression", "string_literal",
             "character_literal", "true", "false", "null_literal", "text_block":
            return true
        case "decimal_integer_literal", "hex_integer_literal", "octal_integer_literal", "binary_integer_literal",
             "decimal_floating_point_literal", "hex_floating_point_literal":
            return true
        case "method_invocation":
            guard let object = value.child(byFieldName: "object"), object.type == "identifier",
                  object.text.first?.isUppercase == true, let name = value.child(byFieldName: "name") else { return false }
            return ["of", "valueOf", "from", "create", "newInstance", "getInstance"].contains(name.text)
        default:
            return false
        }
    }
}
