import EditorIntelligence
import Foundation
import os

private let javaCompletionLog = Logger(subsystem: "Penumbra", category: "Completion")

/// The `EditorIntelligence.CompletionProvider` that turns everything the rest of `JavaIntelligence`
/// builds (the index, type resolution, member lookup, expression typing) into IntelliJ-style
/// completion for a Java document. Active only for `languageIdentifier == "java"`, where it claims
/// the document as primary (see ``CompletionProvider/isPrimary(for:)``) so generic word/snippet
/// suggestions only fill in when it has nothing to say.
///
/// ``JavaCompletionContextClassifier`` decides the site first, and each site gets its own
/// candidates:
/// - **Member access** (`foo.|`): the receiver's members (instance or static), nested types and
///   `class` after a type, subpackages and classes after a package prefix (`java.util.|`).
/// - **Statement position**: locals, implicit-`this` members (static-only in a static context),
///   statically imported members, classes (auto-imported on accept), context keywords.
/// - **`new |`**: classes with their constructor, `<>` for generics, caret in the parentheses.
/// - **`@|`**: annotation types; `@Foo(|` offers the annotation's attributes.
/// - **`import`/`package`**: packages and classes.
/// - **Type-only positions** (`extends`, `implements`, `throws`, `catch (`): classes/interfaces.
/// - **`case |`**: the enum constants of the switch selector's type.
/// - **Class body**: modifiers, types, and `@Override` stubs for supertype methods.
///
/// Items are not prefix-filtered here beyond cheap pre-filtering: ``DefaultRanker`` does
/// IntelliJ-style camel-hump matching and orders by ``CompletionItem/priority``, which this
/// provider sets (locals > own members > inherited > `Object`, deprecated down, expected type up).
public actor JavaCompletionProvider: CompletionProvider {
    public let name = "Java"
    private let index: JavaIndex
    private let classNameCompletionLimit: Int
    /// Set after a Gradle sync. Nil keeps every indexed shard visible (non-Gradle folders, and the
    /// whole-tree fallback while the first sync is still running).
    private var classpathModel: JavaGradleProjectModel?
    private var classpathPaths: JavaIndexPaths?
    /// The last parse, reused when the same text is completed again (re-filtering, a second
    /// Ctrl+Space).
    /// The last parse: its tree keeps the text's UTF-8 bytes, which is what a new text is compared with.
    private var cachedParse: (tree: JavaSyntaxTree, stubs: JavaSourceFileStubs)?
    private var lastParseURL: URL?
    /// Owned by this actor, so never used by two parses at once.
    private let parser = JavaSyntaxParser()
    /// Excluded classes and the classes whose static members completion may import.
    private var importPolicy = JavaImportPolicy.intellij
    /// Which postfix templates are offered. The default matches a fresh settings snapshot.
    private var postfixConfiguration = JavaPostfixConfiguration.standard

    public init(index: JavaIndex, classNameCompletionLimit: Int = 100) {
        self.index = index
        self.classNameCompletionLimit = classNameCompletionLimit
    }

    /// Installs or clears the source-set classpath used to scope completion. `nil` sees every shard.
    public func setSourceSetClasspath(_ model: JavaGradleProjectModel?, indexPaths: JavaIndexPaths) {
        classpathModel = model
        classpathPaths = model == nil ? nil : indexPaths
    }

    /// The auto-import settings. An empty static-member list adds nothing to the corpus.
    public func setImportPolicy(_ policy: JavaImportPolicy) {
        importPolicy = policy
    }

    /// Where project-wide usage counts come from (the name index). Without one, ranking is exactly
    /// what it was before statistics: scope buckets, package affinity and the JDK stand-ins.
    public func setUsageStatistics(_ source: (any JavaUsageStatisticsSource)?) {
        usageStatistics = source
    }

    private var usageStatistics: (any JavaUsageStatisticsSource)?

    /// The counts for `stubs`, in one lookup.
    private func usageProfile(for stubs: [JavaClassStub]) async -> JavaUsageProfile {
        guard let usageStatistics, !stubs.isEmpty else { return .empty }
        let names = Array(Set(stubs.map(\.simpleName)))
        return JavaUsageProfile(fileCounts: await usageStatistics.fileCounts(ofIdentifiers: names))
    }

    /// Postfix templates, their per-key toggles, and custom templates.
    /// Test seam: awaited between a phased request's fast update and its slow work, so a test can
    /// hold the slow phase and observe what the popup would already have.
    private var slowPhaseHook: (@Sendable () async -> Void)?

    /// How many slow phases ran, and how many were skipped because their request was superseded.
    private(set) var slowPhaseRunCount = 0
    private(set) var slowPhaseSkipCount = 0
    /// Requests for a Java document that reached the provider's actor (a counter for tests).
    private(set) var requestCount = 0
    /// Requests that were cancelled before the provider's actor reached them and so never parsed (a counter for tests).
    private(set) var obsoleteRequestSkipCount = 0
    /// Test seam: awaited by a request's task after it starts and before it asks the provider's actor to work, so a
    /// test can cancel a request at the one point where it has not yet parsed. Read under a lock, not through the
    /// actor, so a request pays no extra hop for it.
    private nonisolated let requestStartHook = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)

    nonisolated func setRequestStartHook(_ hook: (@Sendable () async -> Void)?) {
        requestStartHook.withLock { $0 = hook }
    }

    /// How many update streams were ended by their consumer going away (a counter for tests: it is how a test
    /// knows a cancellation has reached the provider before it lets a held request go on).
    nonisolated let terminationCount = OSAllocatedUnfairLock(initialState: 0)

    func setSlowPhaseHook(_ hook: (@Sendable () async -> Void)?) {
        slowPhaseHook = hook
    }

    public func setPostfixConfiguration(_ configuration: JavaPostfixConfiguration) {
        postfixConfiguration = configuration
    }

    public nonisolated func isPrimary(for context: CompletionContext) -> Bool {
        context.document.languageIdentifier == "java"
    }

    public func provide(context: CompletionContext) async -> [CompletionItem] {
        var items: [CompletionItem] = []
        for await update in provideUpdates(context: context) {
            items = update.items
        }
        return items
    }

    public nonisolated func provideUpdates(context: CompletionContext) -> AsyncStream<CompletionUpdate> {
        CompletionLatencyTrace.record(context.traceID, "java:called")
        return AsyncStream { continuation in
            let task = Task {
                CompletionLatencyTrace.record(context.traceID, "java:taskStart")
                if let hook = self.requestStartHook.withLock({ $0 }) { await hook() }
                // Phased handlers publish their fast update through this as soon as they have it;
                // the array `updates(for:)` returns then holds only what was not yet published.
                let sink: @Sendable (CompletionUpdate) -> Void = { update in
                    if !Task.isCancelled { continuation.yield(update) }
                }
                let updates = await JavaCompletionStreaming.$emit.withValue(sink) { await self.updates(for: context) }
                for update in updates {
                    if Task.isCancelled { break }
                    continuation.yield(update)
                }
                continuation.finish()
            }
            continuation.onTermination = { [terminationCount] _ in
                task.cancel()
                terminationCount.withLock { $0 += 1 }
            }
        }
    }

    private func updates(for context: CompletionContext) async -> [CompletionUpdate] {
        CompletionLatencyTrace.record(context.traceID, "java:actor")
        guard context.document.languageIdentifier == "java" else {
            return [CompletionUpdate(items: [], isFinished: true)]
        }
        // A newer request cancels this one, and this task may have waited for the actor behind the request
        // that was running. Parsing is not cancellable, so the check is made before it starts: nothing
        // downstream reads what an obsolete request would build.
        guard !Task.isCancelled else {
            obsoleteRequestSkipCount += 1
            return []
        }
        requestCount += 1
        // Anonymous class bodies become types for the length of this request (`this.` inside
        // `new Runnable() { … }`, `var o = new Object() { int x; }`).
        return await withAnonymousClasses(for: context) {
            // A second Ctrl+Space looks past the source set's classpath, like IntelliJ's second
            // basic-completion invocation.
            if context.invocationCount < 2, let scope = self.scope(for: context.document.url) {
                CompletionLatencyTrace.record(context.traceID, "java:scopeComputed", "shards=\(scope.count)")
                // In a named module, only the exported packages of the modules it reads (F16).
                let modules = self.moduleVisibility(for: context.document.url)
                CompletionLatencyTrace.record(context.traceID, "java:modulesComputed")
                return await JavaIndex.$queryModules.withValue(modules) {
                    await JavaIndex.$queryScope.withValue(scope) {
                        await self.provideInScope(context: context)
                    }
                }
            }
            return await self.provideInScope(context: context)
        }
    }

    func scope(for file: URL?) -> Set<String>? {
        guard let file, let classpathModel, let classpathPaths else { return nil }
        return classpathModel.visibleShardPaths(forFile: file, paths: classpathPaths)
    }

    func moduleVisibility(for file: URL?) -> JavaModuleVisibility? {
        guard let file, let classpathModel, let classpathPaths else { return nil }
        return classpathModel.moduleVisibility(forFile: file, paths: classpathPaths)
    }

    var javaIndex: JavaIndex {
        index
    }

    /// Whether `text` is, byte for byte, what `tree` was parsed from. Not `String ==`: that compares
    /// canonical equivalence, so it can call two different byte strings equal (and a tree is only
    /// good for the bytes it was parsed from), and for any text with a non-ASCII character it walks
    /// normalized scalars instead of comparing memory (0.07 ms for ASCII, 0.8 ms with a single `é`,
    /// on a 120,000-line file).
    private static func text(_ text: String, hasTheBytesOf tree: JavaSyntaxTree) -> Bool {
        var text = text
        return text.withUTF8 { buffer in
            buffer.count == tree.sourceBytes.count && tree.sourceBytes.withUnsafeBufferPointer { bytes in
                buffer.count == 0 || memcmp(buffer.baseAddress!, bytes.baseAddress!, buffer.count) == 0
            }
        }
    }

    /// Parses `text`, reusing the previous tree for `url` when one exists so only the changed
    /// region is reparsed. `caching` is false for a speculative buffer (an inline suggestion
    /// spliced in) that must not replace the document's cached tree.
    func parse(_ text: String, url: URL, caching: Bool = true) -> (tree: JavaSyntaxTree, stubs: JavaSourceFileStubs)? {
        if let cachedParse, Self.text(text, hasTheBytesOf: cachedParse.tree) {
            return (cachedParse.tree, cachedParse.stubs)
        }
        let tree: JavaSyntaxTree
        let stubs: JavaSourceFileStubs
        // Consecutive requests in one document differ by what was typed plus where the dummy
        // identifier sits, so the previous tree is reused: the difference becomes one tree-sitter
        // edit on a copy of it (an earlier request suspended mid-lookup may still be reading the
        // original) and only the changed region is reparsed. When that edit is inside one method
        // body the previous stubs are reused too, moved past it (``JavaStubReuse``).
        if let cachedParse, lastParseURL == url,
           let result = JavaStubReuse.reparse(previous: (cachedParse.tree, cachedParse.stubs), to: text, parser: parser, url: url) {
            tree = result.tree
            stubs = result.stubs
        } else {
            guard let parsed = JavaCompletionStageTimer.measure("parse", { parser.parse(text) }) else { return nil }
            tree = parsed
            stubs = JavaCompletionStageTimer.measure("stubs") { JavaSourceStubBuilder.build(tree: parsed, url: url) }
        }
        if caching {
            cachedParse = (tree, stubs)
            lastParseURL = url
        }
        return (tree, stubs)
    }

    // MARK: - Request

    /// Everything one completion request works from.
    private struct Request {
        let text: String
        let bytes: [UInt8]
        let tree: JavaSyntaxTree
        let fileStubs: JavaSourceFileStubs
        let prefix: String
        let prefixStart: Int
        let cursor: Int
        var context: JavaResolutionContext
        let factory: JavaCompletionItemFactory
        let importer: JavaImportInserter
        let invocationCount: Int
        let mode: CompletionMode
        let isManual: Bool
        let filter: CompletionContext.Filter
        let commandMode: CompletionContext.CommandMode?
        let range: EditorIntelligence.TextRange
        let fileURL: URL
        /// Correlates this request with ``CompletionLatencyTrace``.
        let traceID: Int

        var semantic: JavaSemanticRequest {
            JavaSemanticRequest(source: text, bytes: bytes, tree: tree, locals: [], context: context, index: index)
        }
        let index: JavaIndex
    }

    /// Inserted at the caret before parsing, like IntelliJ's dummy identifier: `this.` or
    /// `new ` followed by nothing makes tree-sitter collapse the enclosing declaration into an
    /// `ERROR` node, while `this.__penumbra__` parses cleanly. Offsets before the caret are
    /// unchanged, which is all completion looks at.
    static let dummyIdentifier = "__penumbra__"

    /// `text` with ``dummyIdentifier`` inserted at `utf16Offset`, and the repairs described on
    /// ``JavaCompletionRepair``.
    static func repairedText(_ text: String, insertingDummyAt utf16Offset: Int) -> String {
        JavaCompletionRepair.repair(text, insertingDummyAtUTF16Offset: utf16Offset).text
    }

    /// Runs `body` with anonymous class bodies resolvable as types (see ``JavaAnonymousClass``).
    private func withAnonymousClasses<T>(for context: CompletionContext, _ body: () async -> T) async -> T {
        let fileURL = context.document.url ?? URL(fileURLWithPath: "/unsaved/\(context.document.id).java")
        return await JavaAnonymousClass.$registry.withValue(JavaAnonymousClass.Registry(fileURL: fileURL)) { await body() }
    }

    /// ``makeRequest(context:)`` plus the anonymous class bodies around the caret entered as the
    /// innermost types, outermost body first. Needs a registry in scope.
    private func makeScopedRequest(context: CompletionContext) async -> Request? {
        guard var request = makeRequest(context: context) else { return nil }
        CompletionLatencyTrace.record(context.traceID, "java:textParsed")
        // Local classes share the anonymous registry. Bind them before anonymous bodies so a
        // `new` inside a local class resolves against that class, and so `Acc::new` sees `Acc`.
        if JavaAnonymousClass.registry != nil {
            let bound = JavaAnonymousClass.bindLocalClasses(
                in: request.tree, atByteOffset: min(request.prefixStart, request.cursor),
                context: request.context, fileURL: request.fileURL
            )
            request.context = request.context.withLocalClasses(bound.localTypes, enclosing: bound.enclosing)
        }
        for creation in JavaAnonymousClass.enclosingCreations(in: request.tree, atByteOffset: request.cursor).reversed() {
            if let anonymous = await JavaAnonymousClass.stub(for: creation, context: request.context, index: index) {
                request.context = request.context.entering(type: anonymous)
            }
        }
        return request
    }

    private func makeRequest(context: CompletionContext) -> Request? {
        // Open project files are file-backed: the snapshot keeps the bytes behind a range reader
        // and `text` is nil. Completion still has to parse the buffer the caret is in.
        let originalText = JavaCompletionStageTimer.measure("fullText") { JavaNavigationText.fullText(of: context.document) }
        let repaired = JavaCompletionStageTimer.measure("repair") {
            JavaCompletionRepair.repair(originalText, insertingDummyAtUTF16Offset: context.cursor.position.utf16Offset)
        }
        let text = repaired.text
        let fileURL = context.document.url ?? URL(fileURLWithPath: "/unsaved/\(context.document.id).java")
        CompletionLatencyTrace.record(context.traceID, "java:repaired")
        guard let (tree, fileStubs) = parse(text, url: fileURL) else { return nil }
        CompletionLatencyTrace.record(context.traceID, "java:parsed")

        // The tree keeps the text's UTF-8 bytes; this is a reference to that array, not a copy.
        let bytes = tree.sourceBytes
        let (prefixStart, cursor) = JavaCompletionStageTimer.measure("offsets") {
            Self.requestOffsets(for: context, repaired: repaired, bytes: bytes, text: text)
        }
        let resolutionContext = JavaCompletionStageTimer.measure("resolutionContext") {
            Self.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: min(prefixStart, cursor))
        }
        return Request(
            text: text, bytes: bytes, tree: tree, fileStubs: fileStubs, prefix: context.prefix,
            prefixStart: prefixStart, cursor: cursor, context: resolutionContext,
            factory: JavaCompletionItemFactory(range: context.range, source: name),
            importer: JavaImportInserter(text: text, bytes: bytes, tree: tree, fileStubs: fileStubs, policy: importPolicy),
            invocationCount: context.invocationCount,
            mode: context.mode,
            isManual: context.trigger == .manual,
            filter: context.filter,
            commandMode: context.commandMode,
            range: context.range,
            fileURL: fileURL,
            traceID: context.traceID,
            index: index
        )
    }

    /// The UTF-8 offsets of the range start and the caret. Repairing the text already found the caret,
    /// and the range starts a few units before it, so nothing is converted from the beginning again.
    private static func requestOffsets(
        for context: CompletionContext, repaired: JavaCompletionRepair.Result, bytes: [UInt8], text: String
    ) -> (prefixStart: Int, cursor: Int) {
        let cursorUTF16 = context.cursor.position.utf16Offset
        let startUTF16 = context.range.start.utf16Offset
        if repaired.reachedRequestedOffset, startUTF16 >= 0, startUTF16 <= cursorUTF16 {
            let start = bytes.withUnsafeBufferPointer {
                JavaUTF8Offsets.byteOffset(movingBackUTF16Units: cursorUTF16 - startUTF16, from: repaired.caretByteOffset, in: $0)
            }
            return (start, repaired.caretByteOffset)
        }
        return (Self.utf8ByteOffset(forUTF16Offset: startUTF16, in: text), Self.utf8ByteOffset(forUTF16Offset: cursorUTF16, in: text))
    }

    /// What one request classified and resolved, without building items: the completion corpus
    /// scorecard checks these separately from the candidate list.
    struct Diagnosis {
        let site: JavaCompletionSite
        let receiverType: JavaTypeRef?
        let receiverIsTypeReference: Bool
        let expected: [JavaTypeRef]
    }

    func diagnose(context: CompletionContext) async -> Diagnosis? {
        await withAnonymousClasses(for: context) { await diagnoseInScope(context: context) }
    }

    private func diagnoseInScope(context: CompletionContext) async -> Diagnosis? {
        guard let request = await makeScopedRequest(context: context) else { return nil }
        let site = JavaCompletionContextClassifier.classify(bytes: request.bytes, tree: request.tree, prefixStart: request.prefixStart)
        var receiverType: JavaTypeRef?
        var isTypeReference = false
        var expected: [JavaTypeRef] = []
        switch site {
        case .memberAccess(let dotOffset):
            let receiver = await JavaExpressionTyper.receiverInfo(
                source: request.text, realTree: request.tree, dotOffset: dotOffset, context: request.context, index: index
            )
            receiverType = receiver?.type
            isTypeReference = receiver?.isTypeReference ?? false
            expected = await JavaExpectedType.infer(
                at: Self.expressionStart(beforeDot: dotOffset, bytes: request.bytes), request: request.semantic
            )
        case .methodReference(let colonOffset):
            var bytes = request.bytes
            bytes[colonOffset] = UInt8(ascii: " ")
            bytes[colonOffset + 1] = UInt8(ascii: ".")
            let receiver = await JavaExpressionTyper.receiverInfo(
                source: String(decoding: bytes, as: UTF8.self), realTree: request.tree, dotOffset: colonOffset + 1,
                context: request.context, index: index
            )
            receiverType = receiver?.type
            isTypeReference = receiver?.isTypeReference ?? false
        case .newExpression:
            expected = await JavaExpectedType.infer(at: Self.newKeywordStart(before: request.prefixStart, bytes: request.bytes), request: request.semantic)
        case .statement, .caseLabel:
            let locals = await JavaExpressionTyper.resolvingVarLocals(
                request.tree.visibleLocals(atByteOffset: request.cursor), context: request.context, index: index
            )
            let semantic = JavaSemanticRequest(
                source: request.text, bytes: request.bytes, tree: request.tree, locals: locals, context: request.context, index: index
            )
            expected = await JavaExpectedType.infer(at: request.prefixStart, request: semantic)
        default:
            break
        }
        return Diagnosis(site: site, receiverType: receiverType, receiverIsTypeReference: isTypeReference, expected: expected)
    }

    private func provideInScope(context: CompletionContext) async -> [CompletionUpdate] {
        guard let request = await makeScopedRequest(context: context) else { return finished([]) }
        CompletionLatencyTrace.record(context.traceID, "java:requestBuilt")
        let bytes = request.bytes
        let tree = request.tree
        let text = request.text
        let prefixStart = request.prefixStart
        let resolutionContext = request.context

        if request.commandMode == .dotDot {
            return finished(await commandItems(request: request))
        }
        let site = JavaCompletionStageTimer.measure("classify") {
            JavaCompletionContextClassifier.classify(bytes: bytes, tree: tree, prefixStart: prefixStart)
        }
        CompletionLatencyTrace.record(context.traceID, "java:classified", "\(String(describing: site).prefix(24))")
        javaCompletionLog.debug("java site=\(String(describing: site), privacy: .public) enclosing=\(resolutionContext.enclosingTypeQualifiedNames, privacy: .public)")
        if request.filter == .templates {
            switch site {
            case .memberAccess(let dotOffset):
                return finished(await postfixItems(dotOffset: dotOffset, source: text, request: request, knownReceiver: nil))
            case .statement, .caseLabel:
                return finished(liveTemplates(site: .statement, request: request, includeWhenPrefixEmpty: true))
            case .classBody:
                return finished(liveTemplates(site: .classBody, request: request, includeWhenPrefixEmpty: true))
            default:
                return finished([])
            }
        }
        switch site {
        case .stringOrComment:
            return finished([])
        case .memberAccess(let dotOffset):
            var items = await memberAccessItems(dotOffset: dotOffset, source: text, request: request)
            CompletionLatencyTrace.record(request.traceID, "java:memberAccessDone")
            if request.commandMode == .singleDot {
                items += await commandItems(request: request)
                CompletionLatencyTrace.record(request.traceID, "java:commandsBuilt")
            }
            return finished(items)
        case .methodReference(let colonOffset):
            return finished(await methodReferenceItems(colonOffset: colonOffset, request: request))
        case .importPath(let qualifier, let isStatic):
            return finished(await importItems(qualifier: qualifier, isStatic: isStatic, request: request))
        case .packagePath(let qualifier):
            return finished(await index.subpackages(of: qualifier).map { request.factory.packageItem($0) })
        case .annotation:
            return await annotationUpdates(request: request)
        case .annotationAttribute(let annotationName):
            return finished(await annotationAttributeItems(annotationName: annotationName, request: request))
        case .annotationValue(let annotationName, let attribute):
            let items = await annotationValueItems(annotationName: annotationName, attribute: attribute, request: request)
            if !items.isEmpty { return finished(items) }
            return await statementUpdates(request: request)
        case .newExpression:
            return await newExpressionUpdates(request: request)
        case .typeOnly(let keyword):
            return await typeOnlyUpdates(keyword: keyword, request: request)
        case .caseLabel(let selectorText):
            let items = await caseLabelItems(selectorText: selectorText, request: request)
            if !items.isEmpty { return finished(items) }
            return await statementUpdates(request: request)
        case .classBody:
            return await classBodyUpdates(request: request)
        case .topLevel:
            return finished(Self.topLevelKeywords.map { request.factory.keywordItem($0) })
        case .statement:
            return await statementUpdates(request: request)
        case .cast:
            return await castUpdates(request: request)
        }
    }

    private func finished(_ items: [CompletionItem], advertisement: String? = nil, emptyText: String? = nil) -> [CompletionUpdate] {
        [CompletionUpdate(items: items, isFinished: true, advertisement: advertisement, emptyText: emptyText)]
    }

    /// Resolution context at `byteOffset`: package-qualified enclosing types (innermost first)
    /// plus the type parameters of enclosing types and methods.
    static func resolutionContext(in tree: JavaSyntaxTree, fileStubs: JavaSourceFileStubs, atByteOffset byteOffset: Int) -> JavaResolutionContext {
        let enclosing = enclosingTypeContext(in: tree, atByteOffset: byteOffset)
        let qualified = enclosing.qualifiedNames.map { name in
            fileStubs.packageName.isEmpty ? name : "\(fileStubs.packageName).\(name)"
        }
        return JavaResolutionContext(
            packageName: fileStubs.packageName,
            imports: fileStubs.imports,
            enclosingTypeQualifiedNames: qualified,
            typeParameterNames: enclosing.typeParameterNames.union(methodTypeParameters(in: tree, atByteOffset: byteOffset)),
            typeParameterBounds: typeParameterBounds(in: tree, atByteOffset: byteOffset)
        )
    }

    /// Bounds of the type parameters of every enclosing type and method, leftmost first and
    /// innermost winning. Every `type_bound` child is a bound (`T extends A & B` keeps both).
    static func typeParameterBounds(in tree: JavaSyntaxTree, atByteOffset byteOffset: Int) -> [String: [JavaTypeRef]] {
        let declarations: Set<String> = [
            "class_declaration", "interface_declaration", "record_declaration", "method_declaration", "constructor_declaration"
        ]
        var bounds: [String: [JavaTypeRef]] = [:]
        var shadowed = Set<String>()
        var current: SyntaxNode? = tree.node(atByteOffset: byteOffset)
        while let node = current {
            if declarations.contains(node.type), let parameters = node.child(byFieldName: "type_parameters") {
                for parameter in parameters.namedChildren(ofType: "type_parameter") {
                    guard let name = parameter.namedChildren.first(where: { $0.type == "type_identifier" || $0.type == "identifier" })?.text,
                          shadowed.insert(name).inserted else { continue }
                    if let bound = parameter.firstNamedChild(ofType: "type_bound") {
                        let converted = bound.namedChildren.map(JavaTypeNodeConverter.convert)
                        if !converted.isEmpty {
                            bounds[name] = converted
                        }
                    }
                }
            }
            current = node.parent
        }
        return bounds
    }

    // MARK: - Member access

    /// The last few dozen bytes before `offset`, for a log line that says which receiver failed.
    static func receiverSnippet(before offset: Int, in bytes: [UInt8]) -> String {
        let end = min(max(offset, 0), bytes.count)
        return String(decoding: bytes[max(0, end - 48)..<end], as: UTF8.self)
    }

    private func memberAccessItems(dotOffset: Int, source: String, request: Request) async -> [CompletionItem] {
        guard let receiver = await JavaCompletionStageTimer.measure("receiver", {
            await JavaExpressionTyper.receiverInfo(
                source: source, bytes: request.bytes,
                realTree: request.tree, dotOffset: dotOffset, context: request.context, index: index
            )
        }) else {
            // Unresolved, not empty: a receiver that does not type is the usual reason for "no
            // suggestions", and it should be told apart from a type that simply has no members.
            javaCompletionLog.debug("java receiver could not be typed: \(Self.receiverSnippet(before: dotOffset, in: request.bytes), privacy: .private)")
            return []
        }
        CompletionLatencyTrace.record(request.traceID, "java:receiverTyped")
        javaCompletionLog.debug("java receiver=\(String(describing: receiver.type), privacy: .public) static=\(receiver.isTypeReference)")
        if let packageName = receiver.packageName {
            return await packageMemberItems(packageName: packageName, request: request)
        }
        let expected = await JavaExpectedType.infer(at: Self.expressionStart(beforeDot: dotOffset, bytes: request.bytes), request: request.semantic)
        CompletionLatencyTrace.record(request.traceID, "java:expectedTyped")
        let assignability = JavaAssignability(index: index, context: request.context)
        let mode: JavaMemberLookupMode = receiver.isTypeReference ? .staticOnly : .instance
        let members = await JavaCompletionStageTimer.measure("members") {
            await JavaMemberLookup.members(
                of: receiver.type, mode: mode, context: request.context, index: index, qualifier: receiver.memberQualifier
            )
        }
        CompletionLatencyTrace.record(request.traceID, "java:membersLooked", "n=\(members.count) \(String(describing: receiver.type.erasedQualifiedName))")
        let receiverName = receiver.type.erasedQualifiedName
        var items: [CompletionItem] = []
        items.reserveCapacity(members.count + 4)
        let assignedName = JavaExpectedType.assignedName(
            at: Self.expressionStart(beforeDot: dotOffset, bytes: request.bytes), bytes: request.bytes
        )
        for member in members {
            let matches = await Self.matchesExpected(member.valueType, expected: expected, assignability: assignability)
            items.append(request.factory.memberItem(
                member, receiverQualifiedName: receiverName ?? "<array>", expectedMatch: matches,
                priorityAdjustment: Self.memberAdjustment(member: member, expected: expected, assignedName: assignedName)
                    // Legal but unidiomatic: a static member reached through an instance.
                    - (!receiver.isTypeReference && member.modifiers.contains(.staticFlag) ? 1 : 0)
            ))
        }
        CompletionLatencyTrace.record(request.traceID, "java:memberItemsBuilt")
        if receiver.packageName == nil {
            items += await postfixItems(dotOffset: dotOffset, source: source, request: request, knownReceiver: receiver)
            CompletionLatencyTrace.record(request.traceID, "java:postfixBuilt")
        }
        if receiver.isTypeReference, let receiverName, let stub = await index.classStub(qualifiedName: receiverName) {
            for inner in stub.innerTypeNames {
                if let innerStub = await index.classStub(qualifiedName: inner) {
                    items.append(request.factory.classItem(innerStub, importDecision: .none, priority: JavaCompletionPriority.ownMember))
                }
            }
            items.append(request.factory.keywordItem("class", priority: JavaCompletionPriority.inheritedMember))
            if request.context.enclosingTypeQualifiedNames.dropFirst().contains(receiverName) {
                items.append(request.factory.keywordItem("this", priority: JavaCompletionPriority.inheritedMember))
            }
        }
        return items
    }

    /// Where the expression that ends with `receiver.` starts, for expected-type inference
    /// (`String s = foo.|` expects a `String` from the member).
    private static func expressionStart(beforeDot dotOffset: Int, bytes: [UInt8]) -> Int {
        JavaReceiverScanner.receiverRange(in: bytes, dotOffset: dotOffset)?.lowerBound ?? dotOffset
    }

    private func liveTemplates(site: JavaLiveTemplates.Site, request: Request, includeWhenPrefixEmpty: Bool) -> [CompletionItem] {
        JavaLiveTemplates.items(
            site: site, prefix: request.prefix, includeWhenPrefixEmpty: includeWhenPrefixEmpty,
            bytes: request.bytes, prefixStart: request.prefixStart, tree: request.tree,
            factory: request.factory, source: name
        )
    }

    /// Postfix templates for the expressions that end at `dotOffset`. Empty unless postfix is on
    /// and either a prefix was typed or the request asked for templates only.
    private func postfixItems(
        dotOffset: Int, source: String, request: Request, knownReceiver: JavaReceiverInfo?
    ) async -> [CompletionItem] {
        guard postfixConfiguration.isEnabled else { return [] }
        guard request.filter == .templates || !request.prefix.isEmpty else { return [] }
        let receiver: JavaReceiverInfo?
        if let knownReceiver {
            receiver = knownReceiver
        } else {
            receiver = await JavaExpressionTyper.receiverInfo(
                source: source, realTree: request.tree, dotOffset: dotOffset, context: request.context, index: index
            )
        }
        guard let receiver, receiver.packageName == nil else { return [] }
        let candidates = await postfixCandidates(dotOffset: dotOffset, receiver: receiver, request: request)
        guard !candidates.isEmpty else { return [] }
        let imports = await postfixImports(request)
        let templates = JavaPostfixTemplates(
            bytes: request.bytes, dotOffset: dotOffset, positions: JavaBytePositions(bytes: request.bytes),
            factory: request.factory, source: name,
            takenNames: Set(request.tree.visibleLocals(atByteOffset: request.cursor).map(\.name)),
            configuration: postfixConfiguration, prefix: request.prefix, importer: request.importer
        )
        var items = templates.items(candidates: candidates, imports: imports)
        items += await templates.fieldItems(
            candidates: candidates, source: source, fileURL: request.fileURL, index: index
        )
        return items
    }

    private func postfixImports(_ request: Request) async -> JavaPostfixImports {
        var imports = JavaPostfixImports()
        (imports.optionalName, imports.optionalEdit) = await postfixImport("java.util.Optional", simple: "Optional", request: request)
        (imports.objectsName, imports.objectsEdit) = await postfixImport("java.util.Objects", simple: "Objects", request: request)
        (imports.arraysName, imports.arraysEdit) = await postfixImport("java.util.Arrays", simple: "Arrays", request: request)
        return imports
    }

    private func postfixImport(_ qualified: String, simple: String, request: Request) async -> (String, TextEdit?) {
        guard let stub = await index.classStub(qualifiedName: qualified) else { return (simple, nil) }
        switch request.importer.decision(for: stub) {
        case .none: return (simple, nil)
        case .addImport(let edit): return (simple, edit)
        case .useQualifiedName: return (qualified, nil)
        }
    }

    private func postfixCandidates(
        dotOffset: Int, receiver: JavaReceiverInfo, request: Request
    ) async -> [JavaPostfixCandidate] {
        let ranges = JavaPostfixExpressions.ranges(in: request.tree, dotOffset: dotOffset, bytes: request.bytes)
        guard !ranges.isEmpty else { return [] }
        let primary = JavaExpressionTyper.treeReceiverRange(in: request.tree, dotOffset: dotOffset)
            ?? JavaReceiverScanner.receiverRange(in: request.bytes, dotOffset: dotOffset)
        let locals = request.tree.visibleLocals(atByteOffset: dotOffset)
        let assignability = JavaAssignability(index: index, context: request.context)
        let throwable = JavaTypeRef.classType(qualifiedName: "java.lang.Throwable", arguments: [], outer: nil)
        let closeable = JavaTypeRef.classType(qualifiedName: "java.lang.AutoCloseable", arguments: [], outer: nil)
        let listType = JavaTypeRef.classType(qualifiedName: "java.util.List", arguments: [], outer: nil)
        var candidates: [JavaPostfixCandidate] = []
        for (position, range) in ranges.enumerated() {
            let text = JavaPostfixExpressions.text(bytes: request.bytes, range: range)
            let info: JavaReceiverInfo?
            if position == 0, let primary, range == primary {
                info = receiver
            } else {
                info = await JavaExpressionTyper.typeOfExpression(text, locals: locals, context: request.context, index: index)
            }
            guard let info else { continue }
            let element = await JavaExpressionTyper.iteratedElementType(of: info.type, context: request.context, index: index)
            var isEnum = false
            var hasTypeParameters = false
            if let qualified = info.type.erasedQualifiedName, let stub = await index.classStub(qualifiedName: qualified) {
                isEnum = stub.kind == .enumKind
                hasTypeParameters = !stub.typeParameters.isEmpty
            }
            let matching: [JavaPostfixCustomTemplate]
            if info.isTypeReference {
                matching = []
            } else {
                matching = await matchingCustomTemplates(info.type, isIterable: element != nil, assignability: assignability)
            }
            candidates.append(JavaPostfixCandidate(
                range: range, text: text, type: info.type, elementType: element, isIterable: element != nil,
                isTypeReference: info.isTypeReference, isEnum: isEnum,
                isThrowable: await assignability.isAssignable(info.type, to: throwable),
                isAutoCloseable: await assignability.isAssignable(info.type, to: closeable),
                isList: await assignability.isAssignable(info.type, to: listType),
                hasTypeParameters: hasTypeParameters, matchingCustom: matching
            ))
        }
        return candidates
    }

    private func matchingCustomTemplates(
        _ type: JavaTypeRef, isIterable: Bool, assignability: JavaAssignability
    ) async -> [JavaPostfixCustomTemplate] {
        var matched: [JavaPostfixCustomTemplate] = []
        for template in postfixConfiguration.customTemplates where !template.key.isEmpty {
            if await template.applicable.matches(type, isIterable: isIterable, assignability: assignability) {
                matched.append(template)
            }
        }
        return matched
    }

    // MARK: - Command completion

    /// Java's command items for `..` (and the command section of a single `.`): Introduce
    /// Variable/Field/Constant and Surround With on the receiver expression, and Extract
    /// Method / Surround With on a preceding `for`/`while`/`if` block.
    private func commandItems(request: Request) async -> [CompletionItem] {
        let bytes = request.bytes
        var firstDot = request.prefixStart
        while firstDot > 0, bytes[firstDot - 1] == UInt8(ascii: ".") { firstDot -= 1 }
        guard firstDot < request.prefixStart else { return [] }

        // Positions come from the bytes: decoding the whole prefix as a `String` and counting its
        // `Character`s, four times per request, cost 7 ms at 20,000 lines and 44 ms at 120,000.
        let positions = JavaBytePositions(bytes: bytes)
        func position(ofByte offset: Int) -> TextPosition { positions.position(ofByte: offset) }
        func range(_ bytes: Range<Int>) -> EditorIntelligence.TextRange {
            TextRange(start: position(ofByte: bytes.lowerBound), end: position(ofByte: bytes.upperBound))
        }
        func item(_ label: String, _ action: String, selecting: EditorIntelligence.TextRange) -> CompletionItem {
            CompletionItem(
                label: label, insertText: "", kind: .command, range: request.range,
                source: name, allowsAutoInsert: false,
                command: .editorAction(id: action, selecting: selecting), section: .commands
            )
        }

        var items: [CompletionItem] = []
        if let receiver = JavaExpressionTyper.treeReceiverRange(in: request.tree, dotOffset: firstDot)
            ?? JavaReceiverScanner.receiverRange(in: bytes, dotOffset: firstDot) {
            let selecting = range(receiver)
            items.append(item("Extract Variable…", "extractVariable", selecting: selecting))
            items.append(item("Extract Field…", "extractField", selecting: selecting))
            items.append(item("Extract Constant…", "extractConstant", selecting: selecting))
            items.append(item("Surround With…", "surroundWith", selecting: selecting))
        }
        if let block = Self.statementBlockRange(beforeDotAt: firstDot, bytes: bytes, tree: request.tree) {
            let selecting = range(block)
            items.append(item("Extract Method…", "extractMethod", selecting: selecting))
            if !items.contains(where: { $0.label == "Surround With…" }) {
                items.append(item("Surround With…", "surroundWith", selecting: selecting))
            }
        }
        return items
    }

    /// Statements whose closing `}` `..` can target, read from the parse tree.
    private static let blockStatementTypes: Set<String> = [
        "if_statement", "while_statement", "for_statement", "enhanced_for_statement"
    ]

    /// The byte range of the `for`/`while`/`if` statement whose block closes right before
    /// `dotOffset` (`}..`, whitespace and newlines allowed), header included. The parse tree
    /// decides, so a `}` inside a string does not move the match. The byte scan is the fallback
    /// when that part of the tree is an error, and it also covers `switch`, `catch`,
    /// `synchronized`, `else`, `do` and `try`. `nil` for a method or class body.
    static func statementBlockRange(beforeDotAt dotOffset: Int, bytes: [UInt8], tree: JavaSyntaxTree? = nil) -> Range<Int>? {
        if let tree, let range = treeStatementBlockRange(beforeDotAt: dotOffset, tree: tree, bytes: bytes) {
            return range
        }
        return textualStatementBlockRange(beforeDotAt: dotOffset, bytes: bytes)
    }

    /// The `for`/`while`/`if` node whose last byte is the `}` immediately before the dots.
    private static func treeStatementBlockRange(beforeDotAt dotOffset: Int, tree: JavaSyntaxTree, bytes: [UInt8]) -> Range<Int>? {
        let close = lastNonSpace(before: dotOffset, bytes: bytes)
        guard close >= 0, bytes[close] == UInt8(ascii: "}") else { return nil }
        var node: SyntaxNode? = tree.node(atByteOffset: close)
        while let current = node {
            if blockStatementTypes.contains(current.type), current.endByte == close + 1 {
                return current.byteRange
            }
            node = current.parent
        }
        return nil
    }

    private static func textualStatementBlockRange(beforeDotAt dotOffset: Int, bytes: [UInt8]) -> Range<Int>? {
        let close = lastNonSpace(before: dotOffset, bytes: bytes)
        guard close >= 0, bytes[close] == UInt8(ascii: "}") else { return nil }
        guard let open = matching(brace: UInt8(ascii: "{"), closing: UInt8(ascii: "}"), at: close, bytes: bytes) else { return nil }
        // Walk back over a `(...)` header and its keyword.
        var start = open
        var index = lastNonSpace(before: open, bytes: bytes)
        if index >= 0, bytes[index] == UInt8(ascii: ")"),
           let paren = matching(brace: UInt8(ascii: "("), closing: UInt8(ascii: ")"), at: index, bytes: bytes) {
            start = paren
            index = lastNonSpace(before: paren, bytes: bytes)
            let wordEnd = index + 1
            while index >= 0, isIdentifierByte(bytes[index]) { index -= 1 }
            let keyword = String(decoding: bytes[(index + 1)..<wordEnd], as: UTF8.self)
            guard ["for", "while", "if", "switch", "catch", "synchronized"].contains(keyword) else { return nil }
            start = index + 1
        } else {
            let wordEnd = index + 1
            while index >= 0, isIdentifierByte(bytes[index]) { index -= 1 }
            let keyword = String(decoding: bytes[(index + 1)..<wordEnd], as: UTF8.self)
            guard ["else", "do", "try"].contains(keyword) else { return nil }
            start = index + 1
        }
        return start..<(close + 1)
    }

    /// Index of the last byte before `offset` that is not space, tab, or a newline. `-1` at the start.
    private static func lastNonSpace(before offset: Int, bytes: [UInt8]) -> Int {
        var index = min(offset, bytes.count) - 1
        while index >= 0, isSpaceByte(bytes[index]) { index -= 1 }
        return index
    }

    private static func isSpaceByte(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
            || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
    }

    private static func matching(brace open: UInt8, closing: UInt8, at closeIndex: Int, bytes: [UInt8]) -> Int? {
        var depth = 0
        var index = closeIndex
        while index >= 0 {
            if bytes[index] == closing { depth += 1 }
            if bytes[index] == open {
                depth -= 1
                if depth == 0 { return index }
            }
            index -= 1
        }
        return nil
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$")
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private func packageMemberItems(packageName: String, request: Request) async -> [CompletionItem] {
        var items = await index.subpackages(of: packageName).map { request.factory.packageItem($0) }
        for stub in await index.classes(inPackage: packageName) where stub.outerQualifiedName == nil {
            items.append(request.factory.classItem(stub, importDecision: .none, priority: JavaCompletionPriority.classInScope))
        }
        return items
    }

    private func methodReferenceItems(colonOffset: Int, request: Request) async -> [CompletionItem] {
        // Reuse the `.` receiver scanner: `Foo::` reads like `Foo .`.
        var bytes = request.bytes
        bytes[colonOffset] = UInt8(ascii: " ")
        bytes[colonOffset + 1] = UInt8(ascii: ".")
        let source = String(decoding: bytes, as: UTF8.self)
        guard let receiver = await JavaExpressionTyper.receiverInfo(
            source: source, realTree: request.tree, dotOffset: colonOffset + 1, context: request.context, index: index
        ), receiver.packageName == nil else {
            javaCompletionLog.debug("java method-reference receiver could not be typed: \(Self.receiverSnippet(before: colonOffset, in: request.bytes), privacy: .private)")
            return []
        }
        // `Type::instanceMethod` is legal (the receiver becomes the first argument), so a type
        // reference offers instance methods too.
        let members = await JavaMemberLookup.members(
            of: receiver.type, mode: .instance, context: request.context, index: index, qualifier: receiver.memberQualifier
        )
        var seen = Set<String>()
        var items: [CompletionItem] = []
        for member in members {
            guard case .method = member, seen.insert(member.name).inserted else { continue }
            items.append(request.factory.memberItem(member, receiverQualifiedName: receiver.type.erasedQualifiedName, asMethodReference: true))
        }
        if receiver.isTypeReference {
            items.append(request.factory.keywordItem("new", priority: JavaCompletionPriority.ownMember))
        }
        return items
    }

    // MARK: - Imports

    private func importItems(qualifier: String, isStatic: Bool, request: Request) async -> [CompletionItem] {
        var items = await index.subpackages(of: qualifier).map { request.factory.packageItem($0) }
        if qualifier.isEmpty { return items }
        if let owner = await index.classStub(qualifiedName: qualifier) {
            // `import java.util.Map.|` / `import static java.lang.Math.|`
            for inner in owner.innerTypeNames {
                if let innerStub = await index.classStub(qualifiedName: inner) {
                    items.append(request.factory.classItem(innerStub, importDecision: .none, priority: JavaCompletionPriority.classInScope))
                }
            }
            if isStatic {
                let members = await JavaMemberLookup.members(
                    of: .classType(qualifiedName: qualifier, arguments: [], outer: nil), mode: .staticOnly, context: request.context, index: index
                )
                var seen = Set<String>()
                for member in members where seen.insert(member.name).inserted {
                    items.append(CompletionItem(
                        label: member.name, insertText: member.name,
                        kind: { if case .field = member { return .field } else { return .method } }(),
                        range: request.factory.range, source: name, detail: member.declaringClass,
                        priority: JavaCompletionPriority.ownMember
                    ))
                }
                items.append(request.factory.keywordItem("*"))
            }
            return items
        }
        let packageClasses = await index.classes(inPackage: qualifier).filter { $0.outerQualifiedName == nil }
        let usage = await usageProfile(for: packageClasses)
        for stub in packageClasses {
            items.append(request.factory.classItem(
                stub, importDecision: .none,
                priority: JavaCompletionPriority.classInScope + usage.bonus(for: stub, cap: JavaCompletionPriority.usageCap)
            ))
        }
        items.append(request.factory.keywordItem("*"))
        return items
    }

    // MARK: - Annotations

    private static let commonAnnotations = [
        "java.lang.Override", "java.lang.Deprecated", "java.lang.SuppressWarnings",
        "java.lang.FunctionalInterface", "java.lang.SafeVarargs"
    ]

    private func annotationItems(request: Request) async -> [CompletionItem] {
        var items: [CompletionItem] = []
        if request.prefix.isEmpty {
            var names = Self.commonAnnotations
            names += request.fileStubs.imports.filter { !$0.isStatic && !$0.isOnDemand }.map(\.qualifiedName)
            for name in names {
                guard let stub = await index.classStub(qualifiedName: name), stub.kind == .annotationKind else { continue }
                items.append(request.factory.classItem(stub, importDecision: request.importer.decision(for: stub), priority: JavaCompletionPriority.classInScope))
            }
            return items
        }
        for match in await index.classes(matching: request.prefix, limit: 400) where match.stub.kind == .annotationKind {
            let decision = request.importer.decision(for: match.stub)
            items.append(request.factory.classItem(match.stub, importDecision: decision, priority: classPriority(match.stub, decision: decision, request: request)))
        }
        return items
    }

    private func annotationAttributeItems(annotationName: String, request: Request) async -> [CompletionItem] {
        let type = await JavaTypeResolver.resolve(
            annotationName.contains(".") ? .classType(qualifiedName: annotationName, arguments: [], outer: nil) : .unresolved(simpleName: annotationName, arguments: []),
            context: request.context, index: index
        )
        guard let qualifiedName = type.erasedQualifiedName, let stub = await index.classStub(qualifiedName: qualifiedName) else { return [] }
        return stub.methods.filter { !$0.isConstructor && !$0.modifiers.contains(.staticFlag) }.map { method in
            CompletionItem(
                label: method.name, insertText: "\(method.name) = ", kind: .property, range: request.factory.range, source: name,
                documentation: method.javadoc, detail: JavaCompletionItemFactory.display(method.returnType),
                priority: JavaCompletionPriority.ownMember
            )
        }
    }

    /// Values for an annotation attribute: enum constants (inserted qualified, so they compile
    /// without a static import), booleans, and class literals for `Class` attributes.
    private func annotationValueItems(
        annotationName: String, attribute: String?, request: Request
    ) async -> [CompletionItem] {
        let type = await JavaTypeResolver.resolve(
            annotationName.contains(".") ? .classType(qualifiedName: annotationName, arguments: [], outer: nil) : .unresolved(simpleName: annotationName, arguments: []),
            context: request.context, index: index
        )
        guard let qualifiedName = type.erasedQualifiedName,
              let annotation = await index.classStub(qualifiedName: qualifiedName) else { return [] }
        let attributes = annotation.methods.filter { !$0.isConstructor && !$0.modifiers.contains(.staticFlag) }
        let chosen = attribute.flatMap { name in attributes.first { $0.name == name } }
            ?? (attributes.count == 1 ? attributes.first : attributes.first { $0.name == "value" })
        guard let declaredReturn = chosen?.returnType else { return [] }
        let returnType = await JavaTypeResolver.resolve(declaredReturn, context: request.context, index: index)
        func enumItems(_ name: String, showSimpleName: Bool) async -> [CompletionItem] {
            guard let stub = await index.classStub(qualifiedName: name), stub.kind == .enumKind else { return [] }
            return stub.fields.filter { $0.modifiers.contains(.enumConstant) }.map { field in
                CompletionItem(
                    label: field.name, insertText: showSimpleName ? "\(stub.simpleName).\(field.name)" : "\(stub.qualifiedName).\(field.name)",
                    kind: .enumMember, range: request.factory.range, source: self.name,
                    detail: stub.simpleName, priority: JavaCompletionPriority.ownMember
                )
            }
        }
        switch returnType {
        case .classType(let name, _, _):
            if await index.classStub(qualifiedName: name)?.kind == .enumKind {
                return await enumItems(name, showSimpleName: true)
            }
            if name == "java.lang.Class" || name == "java.lang.Object" {
                return await inScopeClassStubs(request: request).map { stub in
                    CompletionItem(
                        label: "\(stub.simpleName).class", insertText: "\(stub.simpleName).class",
                        kind: .class, range: request.factory.range, source: self.name,
                        detail: stub.packageName, priority: JavaCompletionPriority.classInScope
                    )
                }
            }
            return []
        case .unresolved(let name, let arguments):
            if arguments.isEmpty { return await enumItems(name, showSimpleName: true) }
            return []
        case .primitive(.boolean):
            return ["true", "false"].map { value in
                CompletionItem(label: value, insertText: value, kind: .keyword, range: request.factory.range, source: self.name,
                               priority: JavaCompletionPriority.keyword)
            }
        default:
            return []
        }
    }

    // MARK: - new

    private func newExpressionUpdates(request: Request) async -> [CompletionUpdate] {
        let expected = await JavaExpectedType.infer(at: Self.newKeywordStart(before: request.prefixStart, bytes: request.bytes), request: request.semantic)
        let assignability = JavaAssignability(index: index, context: request.context)
        var fastStubs: [JavaClassStub] = []
        var seen = Set<String>()
        func add(_ stub: JavaClassStub?) {
            guard let stub, stub.kind != .enumKind, stub.kind != .annotationKind, seen.insert(stub.qualifiedName).inserted else { return }
            fastStubs.append(stub)
        }
        for type in expected {
            if let name = type.erasedQualifiedName {
                add(await index.classStub(qualifiedName: name))
                if let standIn = JavaCompletionSuggestions.jdkImplementations[name] {
                    add(await index.classStub(qualifiedName: standIn))
                }
            }
        }
        if request.prefix.isEmpty {
            for stub in await index.classes(inPackage: request.context.packageName) {
                let classType = JavaTypeRef.classType(qualifiedName: stub.qualifiedName, arguments: [], outer: nil)
                if await Self.matchesExpected(classType, expected: expected, assignability: assignability) {
                    add(stub)
                }
            }
        } else {
            for stub in await inScopeClassStubs(request: request) {
                // With no expected type (`throw new I|`, `var x = new I|`) nothing can be filtered
                // out, so every in-scope class is a candidate; leaving them to the capped
                // classpath search lost `java.lang` and imported classes for short prefixes.
                if expected.isEmpty {
                    add(stub)
                    continue
                }
                let classType = JavaTypeRef.classType(qualifiedName: stub.qualifiedName, arguments: [], outer: nil)
                if await Self.matchesExpected(classType, expected: expected, assignability: assignability) {
                    add(stub)
                }
            }
        }
        var slowStubs = await extraNewStubs(request: request, expected: expected, assignability: assignability, excluding: seen)
        if request.prefix.isEmpty {
            slowStubs += await implementationStubs(request: request, expected: expected, assignability: assignability, excluding: seen)
        }
        // Which implementation leads is decided over both phases at once: the project's own most
        // used one when the project clearly reaches for it, otherwise the JDK's conventional one.
        let usage = await usageProfile(for: fastStubs + slowStubs)
        let leader = Self.preferredImplementation(expected: expected, candidates: fastStubs + slowStubs, usage: usage)
        let fast = await constructorItems(fastStubs, expected: expected, assignability: assignability, request: request, usage: usage, leader: leader)
        let slow = await constructorItems(slowStubs, expected: expected, assignability: assignability, request: request, usage: usage, leader: leader)
        // The leader above is chosen over both phases, so these fast items cannot go out before `slow` exists.
        return await phased(fast: fast, request: request, expected: expected, offersClasses: false) { slow }
    }

    /// The implementation offered first after `new`: the candidate the project uses most when at
    /// least two files use it and it beats the conventional stand-in's own count (`ArrayList` for
    /// `List`), else the stand-in, else none.
    static func preferredImplementation(
        expected: [JavaTypeRef], candidates: [JavaClassStub], usage: JavaUsageProfile
    ) -> String? {
        let standIns = Set(expected.compactMap { $0.erasedQualifiedName.flatMap { JavaCompletionSuggestions.jdkImplementations[$0] } })
        let standInUsage = candidates.filter { standIns.contains($0.qualifiedName) }.map { usage.usage(of: $0) }.max() ?? 0
        if let favourite = usage.mostUsed(of: candidates), usage.usage(of: favourite) > standInUsage {
            return favourite.qualifiedName
        }
        return candidates.first { standIns.contains($0.qualifiedName) }?.qualifiedName
    }

    private func constructorItems(
        _ stubs: [JavaClassStub], expected: [JavaTypeRef], assignability: JavaAssignability, request: Request,
        usage: JavaUsageProfile = .empty, leader: String? = nil
    ) async -> [CompletionItem] {
        var items: [CompletionItem] = []
        for stub in stubs where stub.kind != .enumKind && stub.kind != .annotationKind {
            let decision = request.importer.decision(for: stub)
            let classType = JavaTypeRef.classType(qualifiedName: stub.qualifiedName, arguments: [], outer: nil)
            let decisionForNew = await Self.newTypeDecision(classType, expected: expected, assignability: assignability)
            guard decisionForNew.keep else { continue }
            // Preferred implementation: the conventional class for an expected JDK interface
            // (`ArrayList` for `List`) leads the other implementations (`Stack`, `Vector`).
            let preferred = stub.qualifiedName == leader
            items.append(request.factory.constructorItem(
                stub, importDecision: decision,
                priority: classPriority(stub, decision: decision, request: request)
                    + usage.bonus(for: stub, cap: JavaCompletionPriority.usageCapForNew)
                    + (preferred ? JavaCompletionPriority.affinityStep * 4 : 0),
                expectedMatch: decisionForNew.matches, anonymous: JavaCompletionSuggestions.isAnonymous(stub)
            ))
        }
        return items
    }

    /// `List<User> x = new |` with nothing typed: concrete classes assignable to the expected type
    /// from the packages the code is likely to use -- the expected type's own package, this
    /// file's package, its imports, and `java.lang` (`ArrayList`, `LinkedList`, … for `List`) --
    /// and every project class that extends or implements it, wherever it lives (the inheritor
    /// index, ``JavaInheritors``). Library implementations outside those packages still need a
    /// typed prefix.
    private func implementationStubs(
        request: Request, expected: [JavaTypeRef], assignability: JavaAssignability, excluding: Set<String>
    ) async -> [JavaClassStub] {
        let targets = expected.compactMap(\.erasedQualifiedName).filter { $0 != "java.lang.Object" }
        guard !targets.isEmpty else { return [] }
        var packages: [String] = [request.context.packageName, "java.lang"]
        for target in targets {
            if let stub = await index.classStub(qualifiedName: target) { packages.append(stub.packageName) }
        }
        for declaration in request.context.imports where !declaration.isStatic {
            if declaration.isOnDemand {
                packages.append(declaration.qualifiedName)
            } else if let stub = await index.classStub(qualifiedName: declaration.qualifiedName) {
                packages.append(stub.packageName)
            }
        }
        var seenPackages = Set<String>()
        var candidates: [JavaClassStub] = []
        for package in packages where seenPackages.insert(package).inserted {
            candidates += await index.classes(inPackage: package)
        }
        for target in targets {
            candidates += await JavaInheritors.subtypes(of: target, index: index)
        }
        var seen = excluding
        var stubs: [JavaClassStub] = []
        for stub in candidates {
            guard stub.kind == .classKind || stub.kind == .recordKind, !stub.modifiers.contains(.abstractFlag),
                  stub.outerQualifiedName == nil, !stub.qualifiedName.hasPrefix("com.sun."),
                  isAccessibleClass(stub, request: request), !seen.contains(stub.qualifiedName) else { continue }
            let classType = JavaTypeRef.classType(qualifiedName: stub.qualifiedName, arguments: [], outer: nil)
            guard await Self.matchesExpected(classType, expected: expected, assignability: assignability) else { continue }
            seen.insert(stub.qualifiedName)
            stubs.append(stub)
        }
        return stubs
    }

    /// Prefix search for `new`, kept to types assignable to the expected type.
    private func extraNewStubs(
        request: Request, expected: [JavaTypeRef], assignability: JavaAssignability, excluding: Set<String>
    ) async -> [JavaClassStub] {
        guard !request.prefix.isEmpty else { return [] }
        var stubs: [JavaClassStub] = []
        for match in await index.classes(matching: request.prefix, limit: classNameLimit(request)) {
            let stub = match.stub
            guard !excluding.contains(stub.qualifiedName), stub.kind != .enumKind, stub.kind != .annotationKind,
                  isAccessibleClass(stub, request: request) else { continue }
            let classType = JavaTypeRef.classType(qualifiedName: stub.qualifiedName, arguments: [], outer: nil)
            let decisionForNew = await Self.newTypeDecision(classType, expected: expected, assignability: assignability)
            guard decisionForNew.keep else { continue }
            stubs.append(stub)
        }
        return stubs
    }

    private static func newKeywordStart(before prefixStart: Int, bytes: [UInt8]) -> Int {
        let end = JavaCompletionContextClassifier.skipWhitespace(backwardFrom: prefixStart, in: bytes)
        return max(0, end - 3)
    }

    // MARK: - Type-only positions

    private func typeOnlyUpdates(keyword: String, request: Request) async -> [CompletionUpdate] {
        let inScope = await inScopeClassStubs(request: request)
        let fast = await typeOnlyItems(keyword: keyword, request: request, stubs: inScope)
        return await phased(fast: fast, request: request, expected: [], offersClasses: true) {
            let extra = await self.extraClassStubs(request: request, existing: fast)
            return await self.typeOnlyClassItems(keyword: keyword, request: request, stubs: extra)
        }
    }

    private func typeOnlyItems(keyword: String, request: Request, stubs: [JavaClassStub]) async -> [CompletionItem] {
        var items: [CompletionItem] = []
        for typeParameter in request.context.typeParameterNames.sorted() {
            items.append(CompletionItem(
                label: typeParameter, insertText: typeParameter, kind: .type, range: request.factory.range, source: name,
                priority: JavaCompletionPriority.local
            ))
        }
        guard !request.prefix.isEmpty else { return items }
        items += await typeOnlyClassItems(keyword: keyword, request: request, stubs: stubs)
        return items
    }

    private func typeOnlyClassItems(keyword: String, request: Request, stubs: [JavaClassStub]) async -> [CompletionItem] {
        var items: [CompletionItem] = []
        let usage = await usageProfile(for: stubs)
        for stub in stubs {
            switch keyword {
            case "implements":
                guard stub.kind == .interfaceKind else { continue }
            case "extends":
                guard stub.kind == .classKind || stub.kind == .interfaceKind, !stub.modifiers.contains(.finalFlag) else { continue }
            default:
                break
            }
            let decision = request.importer.decision(for: stub)
            var priority = classPriority(stub, decision: decision, request: request, usage: usage)
            if keyword == "catch" || keyword == "throws", stub.simpleName.hasSuffix("Exception") || stub.simpleName.hasSuffix("Error") {
                priority += 1
            }
            items.append(request.factory.classItem(stub, importDecision: decision, priority: priority))
        }
        return items
    }

    // MARK: - case

    private func caseLabelItems(selectorText: String, request: Request) async -> [CompletionItem] {
        let locals = await JavaExpressionTyper.resolvingVarLocals(
            request.tree.visibleLocals(atByteOffset: request.prefixStart), context: request.context, index: index
        )
        guard let selector = await JavaExpressionTyper.typeOfExpression(selectorText, locals: locals, context: request.context, index: index),
              let name = selector.type.erasedQualifiedName,
              let stub = await index.classStub(qualifiedName: name), stub.kind == .enumKind else { return [] }
        return stub.fields.filter { $0.modifiers.contains(.enumConstant) }.map { field in
            CompletionItem(
                label: field.name, insertText: field.name, kind: .enumMember, range: request.factory.range, source: self.name,
                detail: stub.simpleName, priority: JavaCompletionPriority.ownMember
            )
        }
    }

    // MARK: - Class body

    private static let memberModifierKeywords = [
        "public", "private", "protected", "static", "final", "abstract", "synchronized", "native",
        "transient", "volatile", "default", "class", "interface", "enum", "record", "void", "extends",
        "implements", "throws", "permits",
        "boolean", "byte", "char", "short", "int", "long", "float", "double"
    ]

    private func classBodyUpdates(request: Request) async -> [CompletionUpdate] {
        let base = await classBodyItems(request: request, classes: [])
        let inScope = await inScopeClassNameItems(request: request)
        return await phased(fast: base + inScope, request: request, expected: [], offersClasses: true) {
            await self.extraClassNameItems(request: request, existing: base + inScope)
        }
    }

    private func classBodyItems(request: Request, classes: [CompletionItem]) async -> [CompletionItem] {
        var items = Self.memberModifierKeywords.map { request.factory.keywordItem($0) }
        items += classes
        for typeParameter in request.context.typeParameterNames.sorted() {
            items.append(CompletionItem(label: typeParameter, insertText: typeParameter, kind: .type, range: request.factory.range, source: name, priority: JavaCompletionPriority.local))
        }
        items += await overrideItems(request: request)
        items += liveTemplates(site: .classBody, request: request, includeWhenPrefixEmpty: false)
        return items
    }

    /// `@Override` stubs for methods inherited from supertypes that this class doesn't declare yet.
    private func overrideItems(request: Request) async -> [CompletionItem] {
        guard !request.prefix.isEmpty || request.isManual,
              let selfName = request.context.enclosingTypeQualifiedNames.first else { return [] }
        let selfType = JavaTypeRef.classType(qualifiedName: selfName, arguments: [], outer: nil)
        let members = await JavaMemberLookup.members(of: selfType, mode: .instance, context: request.context, index: index)
        let indentation = Self.lineIndentation(before: request.prefixStart, bytes: request.bytes)
        var items: [CompletionItem] = []
        var unimplemented: [CompletionItem] = []
        var unimplementedMethods: [JavaMethodStub] = []
        let samePackage = request.context.packageName
        for member in members {
            guard case .method(let method, let declaringClass) = member, declaringClass != selfName,
                  !method.isConstructor else { continue }
            let modifiers = method.modifiers
            guard !modifiers.contains(.finalFlag), !modifiers.contains(.staticFlag), !modifiers.contains(.privateFlag) else { continue }
            let declaringStub = await index.classStub(qualifiedName: declaringClass)
            let declaringKind = declaringStub?.kind
            // A package-private method of another package is not inherited and cannot be overridden.
            if !modifiers.contains(.publicFlag), !modifiers.contains(.protectedFlag),
               declaringStub?.packageName != samePackage { continue }
            let typeNames = JavaCompletionItemFactory.referencedTypeNames(of: method)
            var typeStubs: [JavaClassStub] = []
            for name in typeNames {
                if let stub = await index.classStub(qualifiedName: name) { typeStubs.append(stub) }
            }
            let plan = request.importer.planAdding(typeStubs)
            let item = request.factory.overrideItem(
                method, isInterfaceMethod: declaringKind == .interfaceKind, indentation: indentation,
                declaringTypeName: declaringClass, qualifiedNames: plan.qualified, additionalEdits: plan.edits
            )
            items.append(item)
            // Members come most-derived first with overrides folded in, so an abstract method
            // still listed here has no implementation anywhere between it and this class.
            let isAbstract = modifiers.contains(.abstractFlag) || (declaringKind == .interfaceKind && !modifiers.contains(.defaultMethod))
            if isAbstract {
                unimplemented.append(item)
                unimplementedMethods.append(method)
            }
        }
        let selfKind = request.fileStubs.classes.first { $0.qualifiedName == selfName }?.kind
        let selfIsConcrete = (selfKind == .classKind || selfKind == .enumKind || selfKind == .recordKind)
            && request.fileStubs.classes.first { $0.qualifiedName == selfName }?.modifiers.contains(.abstractFlag) == false
        if selfIsConcrete, unimplemented.count >= 2 {
            let allNames = Set(unimplementedMethods.flatMap(JavaCompletionItemFactory.referencedTypeNames))
            var stubs: [JavaClassStub] = []
            for name in allNames.sorted() {
                if let stub = await index.classStub(qualifiedName: name) { stubs.append(stub) }
            }
            let plan = request.importer.planAdding(stubs)
            items.append(implementAllItem(
                unimplemented, indentation: indentation, factory: request.factory, additionalEdits: plan.edits
            ))
        }
        return items
    }

    /// One item that inserts every missing abstract method, caret in the first body.
    private func implementAllItem(
        _ stubs: [CompletionItem], indentation: String, factory: JavaCompletionItemFactory,
        additionalEdits: [TextEdit] = []
    ) -> CompletionItem {
        let bodies = stubs.enumerated().map { position, item in
            position == 0 ? item.insertText : item.insertText.replacingOccurrences(of: "$0", with: "")
        }
        return CompletionItem(
            label: "implement methods", insertText: bodies.joined(separator: "\n\n\(indentation)"), kind: .snippet,
            range: factory.range, source: name, filterText: "implement",
            detail: "\(stubs.count) abstract methods", labelDetail: " (\(stubs.map(\.label).joined(separator: ", ")))",
            insertTextIsSnippet: true, additionalEdits: additionalEdits, priority: JavaCompletionPriority.ownMember
        )
    }

    private static func lineIndentation(before offset: Int, bytes: [UInt8]) -> String {
        var lineStart = min(offset, bytes.count)
        while lineStart > 0, bytes[lineStart - 1] != 10 {
            lineStart -= 1
        }
        var end = lineStart
        while end < bytes.count, bytes[end] == 32 || bytes[end] == 9 {
            end += 1
        }
        return String(decoding: bytes[lineStart..<end], as: UTF8.self)
    }

    // MARK: - Statement position

    private static let statementKeywords = [
        "if", "else", "for", "while", "do", "switch", "break", "continue", "return", "throw", "try",
        "catch", "finally", "new", "this", "super", "null", "true", "false", "var", "final",
        "instanceof", "assert", "synchronized", "yield", "case", "default",
        "boolean", "byte", "char", "short", "int", "long", "float", "double"
    ]

    private static let topLevelKeywords = [
        "package", "import", "public", "final", "abstract", "sealed", "non-sealed", "class", "interface", "enum", "record",
        "extends", "implements", "permits"
    ]

    private func statementUpdates(request: Request) async -> [CompletionUpdate] {
        let draft = await statementDraft(request: request)
        return await phased(fast: draft.items, request: request, expected: draft.expected, offersClasses: draft.expected.isEmpty) {
            await self.statementExtras(request: request, draft: draft)
        }
    }

    private struct StatementDraft {
        var items: [CompletionItem]
        var expected: [JavaTypeRef]
        var locals: [JavaLocalVariable]
        var members: [JavaResolvedMember]
    }

    private func statementDraft(request: Request) async -> StatementDraft {
        let rawLocals = request.tree.visibleLocals(atByteOffset: request.cursor)
        let locals = await JavaExpressionTyper.resolvingVarLocals(rawLocals, context: request.context, index: index)
        let semantic = JavaSemanticRequest(source: request.text, bytes: request.bytes, tree: request.tree, locals: locals, context: request.context, index: index)
        // An expected type belongs to the whole expression: when this identifier only starts a
        // longer one (`if (t|ype == x)`, `String s = us|er.getName()`), it constrains nothing here.
        let expected = JavaExpectedType.continuesAsLargerExpression(from: request.prefixStart, bytes: request.bytes)
            ? []
            : await JavaExpectedType.infer(at: request.prefixStart, request: semantic)
        let assignedName = JavaExpectedType.assignedName(at: request.prefixStart, bytes: request.bytes)
        let assignability = JavaAssignability(index: index, context: request.context)
        var items: [CompletionItem] = []
        var members: [JavaResolvedMember] = []

        for local in locals {
            let matches = await Self.matchesExpected(local.type, expected: expected, assignability: assignability)
            items.append(request.factory.localItem(local, expectedMatch: matches))
        }

        let isStatic = Self.isStaticContext(tree: request.tree, offset: request.cursor)
        // Access rules apply on the first invocation only: a second Ctrl+Space also offers members
        // the code can't legally reach (an inherited `private` field, a package-private member
        // from another package), like IntelliJ's second basic completion. Member access after a
        // `.` always checks access. Corpus: `ScopeInheritedPrivate*`, `VisibilityPackageClass*`.
        var seenMembers = Set<String>()
        for (depth, enclosing) in request.context.enclosingTypeQualifiedNames.enumerated() {
            let selfType = JavaTypeRef.classType(qualifiedName: enclosing, arguments: [], outer: nil)
            let mode: JavaMemberLookupMode = isStatic ? .staticOnly : .instance
            let visible = await JavaMemberLookup.members(
                of: selfType, mode: mode, context: request.context, index: index, checkAccess: request.invocationCount <= 1
            )
            if depth == 0 { members = visible }
            for member in visible {
                let key = Self.memberKey(member)
                guard seenMembers.insert(key).inserted else { continue }
                let matches = await Self.matchesExpected(member.valueType, expected: expected, assignability: assignability)
                let base: Double? = depth == 0 ? nil : JavaCompletionPriority.outerMember
                items.append(request.factory.memberItem(
                    member, receiverQualifiedName: enclosing, basePriority: base, expectedMatch: matches,
                    priorityAdjustment: Self.memberAdjustment(member: member, expected: expected, assignedName: assignedName)
                ))
            }
        }
        for member in await JavaStaticImports.members(context: request.context, index: index) {
            guard seenMembers.insert(Self.memberKey(member)).inserted else { continue }
            let matches = await Self.matchesExpected(member.valueType, expected: expected, assignability: assignability)
            items.append(request.factory.memberItem(member, receiverQualifiedName: nil, basePriority: JavaCompletionPriority.staticImport, expectedMatch: matches))
        }

        items += await inScopeClassNameItems(request: request)

        if !request.prefix.isEmpty || request.isManual {
            let expectsBoolean = expected.contains(.primitive(.boolean)) || expected.contains { $0.erasedQualifiedName == "java.lang.Boolean" }
            let allowed = JavaKeywordPosition(tree: request.tree, bytes: request.bytes, offset: request.prefixStart, isStatic: isStatic)
            for keyword in Self.statementKeywords where allowed.permits(keyword) {
                var priority = JavaCompletionPriority.keyword
                if expectsBoolean, keyword == "true" || keyword == "false" { priority += JavaCompletionPriority.expectedTypeBonus }
                if !expected.isEmpty, keyword == "new" || keyword == "null" { priority += 1 }
                items.append(request.factory.keywordItem(keyword, priority: priority))
            }
        }
        items += liveTemplates(site: .statement, request: request, includeWhenPrefixEmpty: false)
        return StatementDraft(items: items, expected: expected, locals: locals, members: members)
    }

    private func statementExtras(request: Request, draft: StatementDraft) async -> [CompletionItem] {
        let assignability = JavaAssignability(index: index, context: request.context)
        var items = await extraClassNameItems(request: request, existing: draft.items)
        let fastMatched = draft.items.contains(where: \.preselect)
        items += await JavaCompletionSuggestions.chains(
            locals: draft.locals, members: draft.members, expected: draft.expected,
            invocationCount: request.invocationCount, mode: request.mode, fastHasExpectedMatch: fastMatched,
            factory: request.factory, context: request.context, index: index, assignability: assignability
        )
        items += JavaCompletionSuggestions.toArrayConversions(locals: draft.locals, expected: draft.expected, factory: request.factory)
        items += JavaCompletionSuggestions.collectionFactories(
            expected: draft.expected, prefix: request.prefix, imports: request.context.imports, factory: request.factory, importer: request.importer
        )
        items += await JavaCompletionSuggestions.functionalTemplates(
            expected: draft.expected, members: draft.members, factory: request.factory, context: request.context, index: index
        )
        items += await staticMemberClassItems(request: request, existing: draft.items + items, expected: draft.expected)
        return items
    }

    /// Public static members of the classes named in the import policy, imported on accept.
    /// The list is empty by default, so this adds nothing until the user names a class.
    private func staticMemberClassItems(
        request: Request, existing: [CompletionItem], expected: [JavaTypeRef]
    ) async -> [CompletionItem] {
        let owners = importPolicy.staticMemberOwners
        guard !owners.isEmpty, !request.prefix.isEmpty else { return [] }
        let assignability = JavaAssignability(index: index, context: request.context)
        var present = Set(existing.map { "\($0.label)|\($0.labelDetail ?? "")" })
        var items: [CompletionItem] = []
        for owner in owners {
            guard let stub = await index.classStub(qualifiedName: owner) else { continue }
            for field in stub.fields where Self.isPublicStatic(field.modifiers) {
                guard JavaCompletionSuggestions.prefixMatches(request.prefix, field.name),
                      !importPolicy.excludesStaticMember(owner: owner, name: field.name),
                      present.insert("\(field.name)|").inserted else { continue }
                let member = JavaResolvedMember.field(field, declaringClass: stub.qualifiedName)
                items.append(await staticMemberItem(
                    member, owner: stub.qualifiedName, request: request, expected: expected, assignability: assignability
                ))
            }
            for method in stub.methods where !method.isConstructor && Self.isPublicStatic(method.modifiers) {
                guard JavaCompletionSuggestions.prefixMatches(request.prefix, method.name),
                      !importPolicy.excludesStaticMember(owner: owner, name: method.name) else { continue }
                let key = "\(method.name)|\(JavaCompletionItemFactory.parameterList(method))"
                guard present.insert(key).inserted else { continue }
                let member = JavaResolvedMember.method(method, declaringClass: stub.qualifiedName)
                items.append(await staticMemberItem(
                    member, owner: stub.qualifiedName, request: request, expected: expected, assignability: assignability
                ))
            }
        }
        return items
    }

    private func staticMemberItem(
        _ member: JavaResolvedMember, owner: String, request: Request, expected: [JavaTypeRef],
        assignability: JavaAssignability
    ) async -> CompletionItem {
        let edits: [TextEdit]
        let insertText: String?
        switch request.importer.decisionForStaticMember(owner: owner, member: member.name) {
        case .none:
            edits = []
            insertText = nil
        case .addImport(let edit):
            edits = [edit]
            insertText = nil
        case .useQualifiedName:
            edits = []
            switch member {
            case .field:
                insertText = "\(owner).\(member.name)"
            case .method:
                insertText = "\(owner).\(member.name)()"
            }
        }
        let matches = await Self.matchesExpected(member.valueType, expected: expected, assignability: assignability)
        return request.factory.memberItem(
            member, receiverQualifiedName: nil, basePriority: JavaCompletionPriority.staticImport,
            expectedMatch: matches, additionalEdits: edits, insertTextOverride: insertText
        )
    }

    private static func isPublicStatic(_ modifiers: JavaModifiers) -> Bool {
        modifiers.contains(.publicFlag) && modifiers.contains(.staticFlag)
    }

    private func classNameLimit(_ request: Request) -> Int {
        request.invocationCount >= 2 ? classNameCompletionLimit * 4 : classNameCompletionLimit
    }

    private func inScopeClassNameItems(request: Request) async -> [CompletionItem] {
        await classItems(stubs: await inScopeClassStubs(request: request), request: request)
    }

    private func extraClassNameItems(request: Request, existing: [CompletionItem]) async -> [CompletionItem] {
        await classItems(stubs: await extraClassStubs(request: request, existing: existing), request: request)
    }

    private func classItems(stubs: [JavaClassStub], request: Request) async -> [CompletionItem] {
        let ownNames = Set(request.context.enclosingTypeQualifiedNames)
        let usage = await usageProfile(for: stubs)
        return stubs.map { stub in
            let decision = ownNames.contains(stub.qualifiedName) ? JavaImportInserter.Decision.none : request.importer.decision(for: stub)
            return request.factory.classItem(stub, importDecision: decision, priority: classPriority(stub, decision: decision, request: request, usage: usage))
        }
    }

    /// Same package, `java.lang`, explicit and on-demand imports, and types declared in this file.
    private func inScopeClassStubs(request: Request) async -> [JavaClassStub] {
        guard !request.prefix.isEmpty else { return [] }
        var seen = Set<String>()
        var stubs: [JavaClassStub] = []
        func consider(_ stub: JavaClassStub) {
            guard JavaCompletionSuggestions.prefixMatches(request.prefix, stub.simpleName), isAccessibleClass(stub, request: request) else { return }
            guard seen.insert(stub.qualifiedName).inserted else { return }
            if case .none = request.importer.decision(for: stub) {
                stubs.append(stub)
            }
        }
        for stub in await index.classes(inPackage: request.context.packageName) { consider(stub) }
        if request.context.packageName != "java.lang" {
            for stub in await index.classes(inPackage: "java.lang") { consider(stub) }
        }
        for declaration in request.context.imports where !declaration.isStatic {
            if declaration.isOnDemand {
                for stub in await index.classes(inPackage: declaration.qualifiedName) { consider(stub) }
            } else if let stub = await index.classStub(qualifiedName: declaration.qualifiedName) {
                consider(stub)
            }
        }
        for stub in request.fileStubs.classes { consider(stub) }
        return stubs
    }

    /// Classpath classes that clear the better-prefix bar, or every prefix match on a second Ctrl+Space.
    private func extraClassStubs(request: Request, existing: [CompletionItem]) async -> [JavaClassStub] {
        guard !request.prefix.isEmpty else { return [] }
        let best = JavaCompletionSuggestions.bestDegree(prefix: request.prefix, items: existing)
        // Keyed by name and package, so `com.acme.other.List` still comes in next to `java.util.List`.
        let present = Set(existing.map { "\($0.label)|\($0.labelDetail ?? "")" })
        var stubs: [JavaClassStub] = []
        for match in await index.classes(matching: request.prefix, limit: classNameLimit(request)) {
            let stub = match.stub
            guard !present.contains("\(stub.simpleName)|\(JavaCompletionItemFactory.classTail(stub))"),
                  isAccessibleClass(stub, request: request) else { continue }
            guard JavaCompletionSuggestions.admitsExtraClass(
                prefix: request.prefix, simpleName: stub.simpleName, invocationCount: request.invocationCount, best: best
            ) else { continue }
            stubs.append(stub)
        }
        return stubs
    }

    private func annotationUpdates(request: Request) async -> [CompletionUpdate] {
        if request.prefix.isEmpty {
            return finished(await annotationItems(request: request))
        }
        let fast = await classItems(
            stubs: await inScopeClassStubs(request: request).filter { $0.kind == .annotationKind }, request: request
        )
        return await phased(fast: fast, request: request, expected: [], offersClasses: true) {
            await self.classItems(
                stubs: await self.extraClassStubs(request: request, existing: fast).filter { $0.kind == .annotationKind }, request: request
            )
        }
    }

    private func castUpdates(request: Request) async -> [CompletionUpdate] {
        let rawLocals = request.tree.visibleLocals(atByteOffset: request.cursor)
        let locals = await JavaExpressionTyper.resolvingVarLocals(rawLocals, context: request.context, index: index)
        let semantic = JavaSemanticRequest(
            source: request.text, bytes: request.bytes, tree: request.tree, locals: locals, context: request.context, index: index
        )
        let paren = max(0, request.prefixStart - 1)
        let expected = await JavaExpectedType.infer(at: paren, request: semantic)
        let casts = JavaCompletionSuggestions.casts(expected: expected, factory: request.factory)
        guard !request.prefix.isEmpty else {
            return await phased(fast: casts, request: request, expected: expected, offersClasses: false) { [] }
        }
        // `(us|` may be a parenthesized value as well as a cast: offer what a statement would.
        let draft = await statementDraft(request: request)
        return await phased(fast: casts + draft.items, request: request, expected: expected, offersClasses: true) {
            await self.statementExtras(request: request, draft: draft)
        }
    }

    /// The fast items go out first, then the merged list. Within a streamed request (`provideUpdates`)
    /// the fast update is published before `slow` runs, so the popup does not wait for the index
    /// scans; the returned array then holds only the final update. Without a sink (`updates(for:)`
    /// called directly) the caller gets both, as before.
    private func phased(
        fast: [CompletionItem], request: Request, expected: [JavaTypeRef], offersClasses: Bool,
        slow: () async -> [CompletionItem]
    ) async -> [CompletionUpdate] {
        let advertisement = JavaCompletionSuggestions.advertisement(
            mode: request.mode, prefix: request.prefix, invocationCount: request.invocationCount,
            expected: expected, offersClasses: offersClasses
        )
        let emptyText = request.mode == .smart ? JavaCompletionSuggestions.smartEmptyText(expected: expected) : nil
        let first = applyMode(fast, request: request, expected: expected)
        let firstUpdate = CompletionUpdate(items: first, isFinished: false, advertisement: advertisement)
        var published = false
        if let emit = JavaCompletionStreaming.emit, !first.isEmpty {
            emit(firstUpdate)
            published = true
        }
        await slowPhaseHook?()
        // A newer request cancels this one (the engine, and the stream's termination). The slow
        // phase is the bulk of the work and nothing downstream reads its result, so it is skipped.
        // This is a phase boundary, not a loop: nothing has been cached from this request yet.
        guard !Task.isCancelled else {
            slowPhaseSkipCount += 1
            return []
        }
        slowPhaseRunCount += 1
        let slowItems = await slow()
        if slowItems.isEmpty {
            return [CompletionUpdate(items: first, isFinished: true, advertisement: advertisement, emptyText: emptyText)]
        }
        let merged = applyMode(fast + slowItems, request: request, expected: expected)
        let final = CompletionUpdate(items: merged, isFinished: true, advertisement: advertisement, emptyText: emptyText)
        return published ? [final] : [firstUpdate, final]
    }

    private func applyMode(_ items: [CompletionItem], request: Request, expected: [JavaTypeRef]) -> [CompletionItem] {
        guard request.mode == .smart else { return items }
        return JavaCompletionSuggestions.filterSmart(items, expected: expected, prefix: request.prefix)
    }

    /// Sinks void methods in an expression, and lifts a method whose name ends like the assigned variable.
    private static func memberAdjustment(member: JavaResolvedMember, expected: [JavaTypeRef], assignedName: String?) -> Double {
        guard case .method(let method, _) = member else { return 0 }
        var adjustment = 0.0
        if !expected.isEmpty, method.returnType == .void { adjustment -= 2 }
        if let assignedName, method.name.lowercased().hasSuffix(assignedName.lowercased()), method.name.count > assignedName.count {
            adjustment += 0.4
        }
        return adjustment
    }

    /// Whether code in this file may name `stub`: public types anywhere, package-private (and
    /// protected nested) types in the same package, private nested types inside the same
    /// top-level type. A second Ctrl+Space shows them all, like IntelliJ.
    private func isAccessibleClass(_ stub: JavaClassStub, request: Request) -> Bool {
        if importPolicy.excludesClass(stub) { return false }
        guard request.invocationCount <= 1, !stub.modifiers.contains(.publicFlag) else { return true }
        if stub.modifiers.contains(.privateFlag) {
            guard let topLevel = request.context.topLevelTypeQualifiedName else { return false }
            return stub.qualifiedName.hasPrefix("\(topLevel).")
        }
        return stub.packageName == request.context.packageName
    }

    /// Package affinity, the class-ranking feature after match tier and expected type: a class
    /// the file names explicitly (same package, single-type import) beats `java.lang`, which beats
    /// an on-demand import; out of scope, `java.*` beats other libraries, which beat JDK internals.
    /// Named steps of 0.25 keep this below the scope buckets in ``JavaCompletionPriority``.
    private func classPriority(
        _ stub: JavaClassStub, decision: JavaImportInserter.Decision, request: Request, usage: JavaUsageProfile = .empty
    ) -> Double {
        classBucketPriority(stub, decision: decision, request: request) + usage.bonus(for: stub, cap: JavaCompletionPriority.usageCap)
    }

    private func classBucketPriority(_ stub: JavaClassStub, decision: JavaImportInserter.Decision, request: Request) -> Double {
        if case .none = decision {
            let context = request.context
            let owner = stub.outerQualifiedName ?? stub.packageName
            if stub.packageName == context.packageName
                || context.imports.contains(where: { !$0.isStatic && !$0.isOnDemand && $0.qualifiedName == stub.qualifiedName }) {
                return JavaCompletionPriority.classInScope + JavaCompletionPriority.affinityStep * 2
            }
            if owner == "java.lang" {
                return JavaCompletionPriority.classInScope + JavaCompletionPriority.affinityStep
            }
            return JavaCompletionPriority.classInScope
        }
        if stub.packageName.hasPrefix("java.") { return JavaCompletionPriority.classOther + JavaCompletionPriority.affinityStep }
        if stub.packageName.hasPrefix("sun.") || stub.packageName.hasPrefix("com.sun.") || stub.packageName.hasPrefix("jdk.internal") {
            return JavaCompletionPriority.classOther - 1
        }
        return JavaCompletionPriority.classOther
    }

    private static func memberKey(_ member: JavaResolvedMember) -> String {
        switch member {
        case .field(let field, _): return "f:\(field.name)"
        case .method(let method, _): return "m:\(method.name)\(JavaCompletionItemFactory.parameterList(method))"
        }
    }

    /// Keep a `new` candidate when it is assignable, or when the expected type never resolved
    /// (a missing `Object` stub must not hide every constructor).
    static func newTypeDecision(
        _ type: JavaTypeRef, expected: [JavaTypeRef], assignability: JavaAssignability
    ) async -> (keep: Bool, matches: Bool) {
        guard !expected.isEmpty else { return (true, false) }
        let matches = await matchesExpected(type, expected: expected, assignability: assignability)
        if matches { return (true, true) }
        let canFilter = expected.contains {
            switch $0 {
            case .classType, .primitive, .array: return true
            default: return false
            }
        }
        return (keep: !canFilter, matches: false)
    }

    static func matchesExpected(_ type: JavaTypeRef?, expected: [JavaTypeRef], assignability: JavaAssignability) async -> Bool {
        guard let type, !expected.isEmpty, type != .void else { return false }
        let resolved = await assignability.resolve(type)
        for candidate in expected where await assignability.isAssignable(resolved, to: candidate) {
            return true
        }
        return false
    }

    /// Inside a `static` method or initializer of the innermost type, only static members of
    /// that type are reachable without a receiver.
    static func isStaticContext(tree: JavaSyntaxTree, offset: Int) -> Bool {
        var current: SyntaxNode? = tree.node(atByteOffset: offset)
        while let node = current {
            switch node.type {
            case "static_initializer":
                return true
            case "method_declaration":
                return node.firstNamedChild(ofType: "modifiers")?.children.contains { $0.type == "static" } == true
            case "class_body", "constructor_declaration":
                return false
            default:
                current = node.parent
            }
        }
        return false
    }

    // MARK: - Enclosing type / offset helpers

    struct EnclosingTypeContext {
        let qualifiedNames: [String]
        let typeParameterNames: Set<String>
    }

    /// Walks up from the node at `byteOffset` collecting enclosing type declarations (innermost
    /// first) by node type. The names are *not* package-qualified; use
    /// ``resolutionContext(in:fileStubs:atByteOffset:)`` for a ready-to-use context. Best-effort,
    /// like the other tree readers: a trailing bare `.` on anything beyond a simple identifier can
    /// collapse the whole declaration into one `ERROR` node with no recoverable class name (see
    /// `JavaReceiverScanner`'s doc comment), in which case this simply returns empty for that one
    /// request -- self-correcting on the next keystroke once the tree is well-formed again.
    static func enclosingTypeContext(in tree: JavaSyntaxTree, atByteOffset byteOffset: Int) -> EnclosingTypeContext {
        let typeDeclarationTypes: Set<String> = [
            "class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"
        ]
        var simpleNames: [String] = [] // innermost first
        var typeParameterNames: Set<String> = []
        var current: SyntaxNode? = tree.node(atByteOffset: byteOffset)
        while let node = current {
            if typeDeclarationTypes.contains(node.type), let nameNode = node.child(byFieldName: "name") {
                simpleNames.append(nameNode.text)
                if let typeParams = node.child(byFieldName: "type_parameters") {
                    for parameter in typeParams.namedChildren(ofType: "type_parameter") {
                        if let paramName = parameter.namedChild(at: 0) {
                            typeParameterNames.insert(paramName.text)
                        }
                    }
                }
            }
            current = node.parent
        }
        guard !simpleNames.isEmpty else { return EnclosingTypeContext(qualifiedNames: [], typeParameterNames: []) }
        // simpleNames is innermost-first; build qualified names by joining from outermost inward.
        var qualifiedNames: [String] = []
        var prefix = ""
        for simpleName in simpleNames.reversed() {
            prefix = prefix.isEmpty ? simpleName : "\(prefix).\(simpleName)"
            qualifiedNames.append(prefix)
        }
        qualifiedNames.reverse() // innermost first, matching JavaResolutionContext's convention
        return EnclosingTypeContext(qualifiedNames: qualifiedNames, typeParameterNames: typeParameterNames)
    }

    /// Type parameters declared by enclosing methods/constructors (`<T> T first(List<T> l)`).
    static func methodTypeParameters(in tree: JavaSyntaxTree, atByteOffset byteOffset: Int) -> Set<String> {
        var names = Set<String>()
        var current: SyntaxNode? = tree.node(atByteOffset: byteOffset)
        while let node = current {
            if node.type == "method_declaration" || node.type == "constructor_declaration",
               let parameters = node.child(byFieldName: "type_parameters") {
                for parameter in parameters.namedChildren(ofType: "type_parameter") {
                    if let name = parameter.child(byFieldName: "name") ?? parameter.namedChild(at: 0) {
                        names.insert(name.text)
                    }
                }
            }
            current = node.parent
        }
        return names
    }

    /// `Document.cursor`/`range` positions are UTF-16 offsets (matching how the rest of Penumbra/
    /// EIP addresses text); everything in `JavaIntelligence` works in UTF-8 byte offsets (matching
    /// tree-sitter). This converts between the two for one position.
    static func utf8ByteOffset(forUTF16Offset utf16Offset: Int, in text: String) -> Int {
        var text = text
        return text.withUTF8 { JavaUTF8Offsets.byteOffset(forUTF16Offset: utf16Offset, in: $0) }
    }

    /// Kept for callers that list Java keywords; completion now offers them by context.
    static let keywords: [String] = [
        "abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class", "continue",
        "default", "do", "double", "else", "enum", "extends", "final", "finally", "float", "for",
        "if", "implements", "import", "instanceof", "int", "interface", "long", "new", "null",
        "permits", "package", "private", "protected", "public", "return", "short", "static", "super", "switch",
        "synchronized", "this", "throw", "throws", "true", "false", "try", "void", "volatile", "while"
    ]
}

extension JavaResolvedMember {
    /// The type an access to this member produces: a field's type, a method's return type.
    var valueType: JavaTypeRef {
        switch self {
        case .field(let field, _): return field.type
        case .method(let method, _): return method.returnType
        }
    }
}

/// Which statement keywords make sense at the caret, from the tree around the dummy identifier:
/// `else` only after an `if`, `catch`/`finally` only after a `try`, `case`/`default` inside a
/// `switch` block, `yield` inside a `switch` expression, `break` in a loop or `switch`, `continue`
/// in a loop, `this`/`super` outside static code, and `instanceof` only after an operand.
struct JavaKeywordPosition {
    private var inLoop = false
    private var inSwitchBlock = false
    private var inSwitchExpression = false
    private var followsIf = false
    private var followsTry = false
    private var followsOperand = false
    private let isStatic: Bool

    init(tree: JavaSyntaxTree, bytes: [UInt8], offset: Int, isStatic: Bool) {
        self.isStatic = isStatic
        var statement: SyntaxNode?
        var current: SyntaxNode? = tree.node(atByteOffset: offset)
        walk: while let node = current {
            switch node.type {
            case "for_statement", "enhanced_for_statement", "while_statement", "do_statement":
                inLoop = true
            case "switch_block":
                inSwitchBlock = true
                if node.parent?.type == "switch_expression" { inSwitchExpression = true }
            case "method_declaration", "constructor_declaration", "lambda_expression", "class_body", "static_initializer", "program":
                break walk
            default:
                break
            }
            if statement == nil, let parent = node.parent,
               ["block", "constructor_body", "switch_block_statement_group", "switch_rule"].contains(parent.type) {
                statement = node
            }
            current = node.parent
        }
        if let statement, let parent = statement.parent,
           let position = parent.namedChildren.firstIndex(where: { $0.startByte == statement.startByte }), position > 0 {
            let previous = parent.namedChildren[position - 1]
            followsIf = previous.type == "if_statement" && previous.child(byFieldName: "alternative") == nil
            followsTry = previous.type == "try_statement" || previous.type == "try_with_resources_statement"
        }
        let before = JavaCompletionContextClassifier.skipWhitespace(backwardFrom: offset, in: bytes)
        // `try { … } ca|` has no `catch` yet, so tree-sitter turns the `try` into an error and the
        // sibling check above can't see it: look at what opened the block that just closed.
        if !followsTry, before > 0, bytes[before - 1] == UInt8(ascii: "}") {
            followsTry = Self.closesTryOrCatchBlock(bytes: bytes, closingBrace: before - 1)
        }
        if before > 0 {
            let previousByte = bytes[before - 1]
            let previousWord = JavaCompletionContextClassifier.word(endingAt: before, in: bytes)
            followsOperand = previousByte == UInt8(ascii: ")") || previousByte == UInt8(ascii: "]")
                || (previousWord.map { !JavaCompletionProvider.keywords.contains($0) } ?? false)
        }
    }

    private static func closesTryOrCatchBlock(bytes: [UInt8], closingBrace: Int) -> Bool {
        guard let open = matchingOpen(bytes: bytes, close: closingBrace, open: UInt8(ascii: "{"), closeByte: UInt8(ascii: "}")) else { return false }
        let headerEnd = JavaCompletionContextClassifier.skipWhitespace(backwardFrom: open, in: bytes)
        if JavaCompletionContextClassifier.word(endingAt: headerEnd, in: bytes) == "try" { return true }
        guard headerEnd > 0, bytes[headerEnd - 1] == UInt8(ascii: ")"),
              let parenOpen = matchingOpen(bytes: bytes, close: headerEnd - 1, open: UInt8(ascii: "("), closeByte: UInt8(ascii: ")")) else { return false }
        let keywordEnd = JavaCompletionContextClassifier.skipWhitespace(backwardFrom: parenOpen, in: bytes)
        let keyword = JavaCompletionContextClassifier.word(endingAt: keywordEnd, in: bytes)
        return keyword == "catch" || keyword == "try"
    }

    private static func matchingOpen(bytes: [UInt8], close: Int, open: UInt8, closeByte: UInt8) -> Int? {
        var depth = 0
        var index = close
        while index >= 0 {
            if bytes[index] == closeByte { depth += 1 }
            if bytes[index] == open {
                depth -= 1
                if depth == 0 { return index }
            }
            index -= 1
        }
        return nil
    }

    func permits(_ keyword: String) -> Bool {
        switch keyword {
        case "else": return followsIf
        case "catch", "finally": return followsTry
        case "case", "default": return inSwitchBlock
        case "yield": return inSwitchExpression
        case "break": return inLoop || inSwitchBlock
        case "continue": return inLoop
        case "this", "super": return !isStatic
        case "instanceof": return followsOperand
        default: return true
        }
    }
}

/// How a streamed request reaches the stream: ``JavaCompletionProvider/provideUpdates(context:)``
/// binds `emit` to the stream's continuation for the duration of one request. A task-local, not
/// actor state, because the provider is re-entrant and several requests are in flight at once.
enum JavaCompletionStreaming {
    @TaskLocal static var emit: (@Sendable (CompletionUpdate) -> Void)?
}
