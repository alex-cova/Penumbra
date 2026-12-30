import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Long method chains (route builders, `StringBuilder` runs) recurse once per link. On a concurrency thread's small
/// stack that must not crash, whatever inspections, typing or completion make of the chain.
final class JavaDeepChainTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required(indexingJDK: true)

    private let source: String = {
        let chain = String(repeating: "\n            .append(String.valueOf(value))", count: 200)
        return """
        package p;

        class T {
            String join(int value) {
                return new StringBuilder()\(chain)
                    .toString();
            }
        }
        """
    }()

    func testInspectingALongChainDoesNotOverflowTheStack() async throws {
        try fixture.add("p/T.java", source)
        let environment = try await fixture.build()
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let found = await JavaInspectionPipeline.inspect(
            text: source, url: fixture.url("p/T.java"), tree: tree, index: environment.index,
            enabled: Set(JavaInspectionRule.allCases), thresholds: .standard, languageLevel: 21
        )
        XCTAssertFalse(found.contains { $0.severity == .error }, "\(found)")
    }

    /// Deeper than the stack can take: the analysis gives up on the method instead of crashing.
    func testADeepConcatenationDoesNotOverflowTheStack() async throws {
        let terms = Array(repeating: "name", count: 3_000).joined(separator: " + ")
        let source = "package p; class T { String join(String name) { return \(terms); } }"
        try fixture.add("p/T.java", source)
        let environment = try await fixture.build()
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        _ = await JavaInspectionPipeline.inspect(
            text: source, url: fixture.url("p/T.java"), tree: tree, index: environment.index,
            enabled: Set(JavaInspectionRule.allCases), thresholds: .standard, languageLevel: 21
        )
    }

    /// The chain is analysed link by link, so a null dereference between links or in an argument is still found.
    func testMistakesInsideAChainAreStillReported() async throws {
        let links = String(repeating: ".trim()", count: 60)
        let appends = String(repeating: ".append(1)", count: 60)
        let source = """
        package p;

        class T {
            private static String none() { return null; }

            String between() {
                return none()\(links);
            }

            String argument() {
                String gone = null;
                return new StringBuilder()\(appends).append(gone.length()).toString();
            }
        }
        """
        try fixture.add("p/T.java", source)
        let environment = try await fixture.build()
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let found = await JavaInspectionPipeline.inspect(
            text: source, url: fixture.url("p/T.java"), tree: tree, index: environment.index,
            enabled: [.nullDereference], thresholds: .standard, languageLevel: 21
        )
        XCTAssertEqual(found.filter { $0.id == JavaInspectionRule.nullDereference.code }.count, 2, "found: \(found.map(\.message))")
    }

    /// Semantic highlighting used to give up past 200 levels of nesting, which a long chain exceeds.
    func testALongChainStillGetsSemanticHighlighting() async {
        let tokens = await JavaSemanticTokenProvider().tokens(for: source)
        XCTAssertEqual(tokens?.contains { $0.kind == .parameter }, true)
    }

    func testTheChainsTypeIsStillFound() async throws {
        try fixture.add("p/T.java", source)
        let environment = try await fixture.build()
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: fixture.url("p/T.java"))
        let offset = try XCTUnwrap(source.range(of: ".toString();")).lowerBound.utf16Offset(in: source)
        let byte = JavaNavigationText.utf8ByteOffset(forUTF16Offset: offset, in: source)
        let resolution = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: byte)
        let chain = String(source[source.range(of: "new StringBuilder()")!.lowerBound..<String.Index(utf16Offset: offset, in: source)])
        let typed = await JavaExpressionTyper.typeOfExpression(chain, locals: [], context: resolution, index: environment.index)
        XCTAssertEqual(typed?.type.erasedQualifiedName, "java.lang.StringBuilder")
    }

    /// Every feature that runs on an open file, over a long chain, a long concatenation and a long `else if` ladder.
    func testEveryFeatureSurvivesADeeplyNestedFile() async throws {
        let chain = String(repeating: ".append(value)", count: 1_500)
        let terms = Array(repeating: "\"a\"", count: 1_500).joined(separator: " + ")
        let ladder = String(repeating: " else if (value == 1) { value++; }", count: 600)
        let source = """
        package p;

        class T {
            String chain(int value) {
                String text = \(terms);
                if (value == 0) { value++; }\(ladder)
                return new StringBuilder()\(chain).toString();
            }
        }
        """
        try fixture.add("p/T.java", source)
        let environment = try await fixture.build()
        let url = fixture.url("p/T.java")
        let index = environment.index
        let paths = JavaIndexPaths(root: fixture.root.appendingPathComponent("cache"))
        let caret = try XCTUnwrap(source.range(of: ".toString();")).lowerBound.utf16Offset(in: source)
        let position = JavaNavigationText.position(utf16Offset: caret, in: source)
        let document = Document(
            url: url, displayName: "T.java", contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "java"
        )
        let whole = EditorIntelligence.TextRange(
            start: JavaNavigationText.position(utf16Offset: 0, in: source),
            end: JavaNavigationText.position(utf16Offset: source.utf16.count, in: source)
        )

        _ = await JavaSemanticTokenProvider(index: index).tokens(for: source)
        _ = await JavaInlayHintProvider(index: index, indexPaths: paths).inlayHints(for: document, in: whole)
        _ = await JavaCodeVisionProvider(index: index, indexPaths: paths, findUsages: JavaFindUsagesProvider(
            index: index, indexPaths: paths
        )).codeVisionAnchors(for: document)
        _ = await JavaLineMarkerProvider(index: index, indexPaths: paths).markers(source: source, fileURL: url)
        _ = await JavaStructureProvider().allStructure(for: source)
        _ = await JavaBreadcrumbProvider().breadcrumbs(for: document)
        _ = await JavaHoverProvider(index: index, indexPaths: paths)
            .provide(context: HoverContext(document: document, cursor: document.cursor, selection: document.selection, trigger: .manual))
        _ = await JavaFormattingProvider().formatDocument(document)
        _ = await JavaSymbolIdentity.symbolID(at: caret + 1, in: source, url: url, environment: environment)
        _ = await JavaFileUsageResolver.usages(of: .type(qualifiedName: "p.T"), source: source, url: url, environment: environment)
        _ = await JavaFindUsagesProvider(index: index, indexPaths: paths).findUsages(source: source, url: url, utf16Offset: caret + 1)
    }

    /// Entry points the editor calls while typing inside the chain, or from its menus.
    func testEveryRequestInsideALongChainSurvives() async throws {
        let chain = String(repeating: ".append(value)", count: 600)
        let source = "package p; class T { String chain(int value) { return new StringBuilder()\(chain).toString(); } }"
        try fixture.add("p/T.java", source)
        let environment = try await fixture.build()
        let url = fixture.url("p/T.java")
        let index = environment.index
        let inArgument = try XCTUnwrap(source.range(of: "value).toString")).lowerBound.utf16Offset(in: source)
        let atToString = try XCTUnwrap(source.range(of: "toString")).lowerBound.utf16Offset(in: source)
        let position = JavaNavigationText.position(utf16Offset: inArgument, in: source)
        let document = Document(
            url: url, displayName: "T.java", contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "java"
        )
        let completion = JavaCompletionProvider(index: index)

        let help = await completion.signatureHelp(for: document, at: position)
        XCTAssertEqual(help?.signatures.isEmpty, false)
        _ = await completion.validate(InlineSuggestion(text: "value"), in: document, at: position)
        let hierarchy = JavaTypeHierarchyProvider(index: index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")))
        let root = await JavaMethodHierarchyProvider(typeHierarchy: hierarchy).rootNode(source: source, fileURL: url, utf16Offset: atToString)
        XCTAssertNotNil(root)
    }

    /// Chains in a field initializer and in a lambda body, a long `&&` condition and a long `else if` ladder.
    private let deeplyNested: String = {
        let chain = String(repeating: ".append(1)", count: 600)
        let conditions = Array(repeating: "value > 0", count: 600).joined(separator: " && ")
        let ladder = String(repeating: " else if (value == 1) { value++; }", count: 600)
        return """
        package p;

        import java.util.function.Supplier;

        class T {
            static final String FIELD = new StringBuilder()\(chain).toString();

            public static void main(String[] args) {
                int value = args.length;
                Supplier<String> supplier = () -> { String built = new StringBuilder()\(chain).toString(); return built; };
                if (\(conditions)) { value++; }\(ladder)
                String text = new StringBuilder()\(chain).toString();
                System.out.println(text + supplier.get());
            }
        }
        """
    }()

    /// Menu, typing and debugger requests on a file that nests deeply in several ways.
    func testMenuAndDebuggerRequestsSurviveADeepFile() async throws {
        let source = deeplyNested
        try fixture.add("p/T.java", source)
        let environment = try await fixture.build()
        let url = fixture.url("p/T.java")
        let caret = try XCTUnwrap(source.range(of: "text + supplier")).lowerBound.utf16Offset(in: source)
        let dot = try XCTUnwrap(source.range(of: ".toString();\n        System")).lowerBound.utf16Offset(in: source) + 1
        let line = source[..<source.index(source.startIndex, offsetBy: caret)].components(separatedBy: "\n").count

        let completion = JavaCompletionProvider(index: environment.index)
        let items = await completion.provide(context: makeCompletionContext(document: document(source, url: url, at: dot), trigger: .manual))
        XCTAssertFalse(items.isEmpty)
        let plan = try await requestEveryAction(at: document(source, url: url, at: caret), index: environment.index)
        XCTAssertEqual(plan.entries.count, 2)
        _ = await JavaAutoImport.edits(in: source, index: environment.index, policy: .intellij, caretUTF16: caret)
        _ = JavaMainMethod.locations(in: source, fileName: "T.java")
        _ = JavaTestDiscovery.discover(source: source, url: url)
        _ = JavaCallSites.calls(onLine: line, in: source)
        _ = JavaStreamChain.chains(onLine: line, in: source)
        _ = try await JavaStructuralSearch.search(JavaStructuralQuery(pattern: "$x$.append($x$)"), in: [url])
    }

    /// Code actions, refactorings and a rename of the local at the document's caret.
    private func requestEveryAction(at document: Document, index: JavaIndex) async throws -> RenamePlan {
        let actions = JavaCodeActionProvider(index: index)
        _ = await actions.codeActions(for: document, at: document.cursor.position, diagnostics: [])
        _ = await actions.bulb(for: document, at: document.cursor.position, diagnostics: [])
        let paths = JavaIndexPaths(root: fixture.root.appendingPathComponent("cache"))
        let candidates = JavaTextScanCandidateSource()
        let refactoring = JavaRefactoringProvider(index: index, indexPaths: paths, candidates: candidates)
        await refactoring.setRoots([fixture.root])
        _ = await refactoring.availableRefactorings(
            RefactoringContext(document: document, cursor: document.cursor, selection: document.selection)
        )
        let rename = JavaRenameProvider(index: index, indexPaths: paths, candidates: candidates)
        await rename.setRoots([fixture.root])
        let context = NavigationContext(document: document, cursor: document.cursor, selection: document.selection, kind: .references)
        _ = await rename.prepareRename(context)
        return try await rename.rename(context, to: "result")
    }

    private func document(_ source: String, url: URL, at offset: Int) -> Document {
        let position = JavaNavigationText.position(utf16Offset: offset, in: source)
        return Document(
            url: url, displayName: "T.java", contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 800, height: 600),
            languageIdentifier: "java"
        )
    }
}
