import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaChangeSignatureTests: XCTestCase {
    private var fixture: JavaReferenceFixture!
    private var markerOffsets: [String: Int] = [:]

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
    }

    func testRenameMethodUpdatesDeclarationAndCallSites() async throws {
        try add("p/Util.java", """
        package p;
        public class Util {
            public static int €twice(int x) { return x * 2; }
        }
        """)
        try add("q/User.java", """
        package q;
        import p.Util;
        class User { int a = Util.twice(1); }
        """)
        let plan = try await plan(request: .init(newName: "doubled", addParameter: nil, removeLastParameter: false))
        XCTAssertNil(plan.blockingError)
        let result = try apply(plan)
        XCTAssertTrue(try XCTUnwrap(result["p/Util.java"]).contains("static int doubled(int x)"))
        XCTAssertTrue(try XCTUnwrap(result["q/User.java"]).contains("Util.doubled(1)"))
    }

    func testAddTrailingParameterInsertsDefaultAtCallSites() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a) {}
            void use() { run(1); }
        }
        """)
        let plan = try await plan(request: .init(
            newName: "run", addParameter: (type: "int", name: "flags", defaultValue: "0"), removeLastParameter: false
        ))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void run(int a, int flags)"))
        XCTAssertTrue(text.contains("run(1, 0);"))
    }

    func testCommentsInParameterAndArgumentListsDoNotChangeArity() async throws {
        try add("p/T.java", """
        package p;
        class T {
            String €run/*m*/(String a /* the item */) { return a; }
            String use() { return run("x" /* why */); }
        }
        """)
        let plan = try await plan(request: .init(
            newName: "run", addParameter: (type: "int", name: "attempt", defaultValue: "0"), removeLastParameter: false
        ))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("int attempt"), text)
        XCTAssertTrue(text.contains(", 0)"), text)
    }

    func testRemoveLastParameterDropsArgumentAtCallSites() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a, String b) {}
            void use() { run(1, "x"); }
        }
        """)
        let plan = try await plan(request: .init(newName: "run", addParameter: nil, removeLastParameter: true))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void run(int a)"))
        XCTAssertTrue(text.contains("run(1);"))
    }

    func testRenameAndAddParameterAcrossOverrideFamily() async throws {
        try add("p/Base.java", "package p; public class Base { public void €work(int a) {} }")
        try add("p/Sub.java", """
        package p;
        public class Sub extends Base {
            @Override public void work(int a) {}
            void f() { work(1); }
        }
        """)
        try add("p/Use.java", "package p; class Use { void g(Base b) { b.work(2); } }")
        let plan = try await plan(
            caretIn: "p/Base.java",
            request: .init(newName: "perform", addParameter: (type: "boolean", name: "flag", defaultValue: "false"), removeLastParameter: false)
        )
        XCTAssertNil(plan.blockingError)
        let result = try apply(plan)
        XCTAssertTrue(try XCTUnwrap(result["p/Base.java"]).contains("public void perform(int a, boolean flag)"))
        XCTAssertTrue(try XCTUnwrap(result["p/Sub.java"]).contains("public void perform(int a, boolean flag)"))
        XCTAssertTrue(try XCTUnwrap(result["p/Sub.java"]).contains("perform(1, false);"))
        XCTAssertTrue(try XCTUnwrap(result["p/Use.java"]).contains("b.perform(2, false);"))
    }

    func testOverloadSiblingsAreUntouched() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a) {}
            void run(String s) {}
            void use() { run(1); run("x"); }
        }
        """)
        let plan = try await plan(request: .init(newName: "go", addParameter: nil, removeLastParameter: false))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void go(int a)"))
        XCTAssertTrue(text.contains("void run(String s)"))
        XCTAssertTrue(text.contains("go(1); run(\"x\");"), text)
    }

    func testLibraryOverrideIsBlocked() async throws {
        let greet = JavaMethodStub(name: "greet", parameters: [], returnType: .void, modifiers: [.publicFlag, .abstractFlag])
        let jarStub = JavaClassStub(
            binaryName: "lib.Greeter", qualifiedName: "lib.Greeter", simpleName: "Greeter", packageName: "lib",
            kind: .interfaceKind, modifiers: [.publicFlag], methods: [greet], origin: .jar(fixture.root.appendingPathComponent("lib.jar"))
        )
        try add("p/T.java", """
        package p;
        class T implements lib.Greeter {
            @Override public void €greet() {}
        }
        """)
        let sourceStubs = JavaSourceStubBuilder.build(source: try XCTUnwrap(fixture.sources["p/T.java"]), url: fixture.url("p/T.java")).classes
        let jarShard = fixture.root.appendingPathComponent("jar.idx")
        let srcShard = fixture.root.appendingPathComponent("src.idx")
        let stamp = JavaStamp(size: 0, modificationDate: 0)
        try JavaIndexShardWriter().write([jarStub], stamp: stamp, to: jarShard)
        try JavaIndexShardWriter().write(sourceStubs, stamp: stamp, to: srcShard)
        let index = JavaIndex()
        await index.setSources([
            .init(precedence: 1, reader: try JavaIndexShardReader(url: srcShard)),
            .init(precedence: 2, reader: try JavaIndexShardReader(url: jarShard))
        ])
        let environment = JavaReferenceEnvironment(index: index, cacheRoot: fixture.root.appendingPathComponent("cache"))
        let caret = try XCTUnwrap(markerOffsets["p/T.java"])
        let plan = await JavaChangeSignature.plan(
            source: try XCTUnwrap(fixture.sources["p/T.java"]), caretOffset: caret, url: fixture.url("p/T.java"),
            request: .init(newName: "hello", addParameter: nil, removeLastParameter: false),
            index: index, candidates: JavaTextScanCandidateSource(), roots: [fixture.root],
            environment: environment, isReadOnly: { _ in false }
        )
        XCTAssertTrue(plan.blockingError?.contains("overrides a library method") == true)
    }

    func testListLayoutKeepsSeparatorsAndTrailingComments() throws {
        let source = "class T { void run(int a /* ms */,\n        String b) {} }"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let method = try XCTUnwrap(tree.rootNode.namedChildren.first(where: { $0.type == "class_declaration" })?
            .child(byFieldName: "body")?.namedChildren.first(where: { $0.type == "method_declaration" }))
        let list = try XCTUnwrap(method.child(byFieldName: "parameters"))
        let items = JavaSyntaxLists.parameters(list)
        let bytes = Array(source.utf8)
        let layout = JavaListLayout(list: list, items: items, bytes: bytes)
        XCTAssertEqual(layout.render([layout.piece(0, bytes: bytes), layout.piece(1, bytes: bytes)]), list.text)
        XCTAssertEqual(
            layout.render([layout.piece(1, bytes: bytes), layout.piece(0, bytes: bytes)]),
            "(String b,\n        int a /* ms */)"
        )
        XCTAssertEqual(layout.render([]), "()")
    }

    // MARK: - Whole parameter list

    private func list(_ rows: [(Int?, String, String, String)]) -> [JavaSignatureParameter] {
        rows.map { JavaSignatureParameter(oldIndex: $0.0, type: $0.1, name: $0.2, callSiteValue: $0.3) }
    }

    func testInsertInTheMiddleReorderAndRemove() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a, String b, long c) {}
            void use() { run(1, "x", 2L); }
        }
        """)
        let plan = try await plan(request: .init(newName: "run", parameters: list([
            (2, "long", "c", ""), (nil, "boolean", "flag", "true"), (0, "int", "a", "")
        ])))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void run(long c, boolean flag, int a)"), text)
        XCTAssertTrue(text.contains("run(2L, true, 1);"), text)
    }

    func testRenameAParameterFollowsTheBodyAndOnlyOverridesThatShareTheName() async throws {
        try add("p/Base.java", """
        package p;
        public class Base {
            public int €calc(int count) { return count + 1; }
        }
        """)
        try add("p/Same.java", """
        package p;
        public class Same extends Base {
            @Override public int calc(int count) { return count * 2; }
        }
        """)
        try add("p/Other.java", """
        package p;
        public class Other extends Base {
            @Override public int calc(int n) { return n * 3; }
        }
        """)
        let plan = try await plan(caretIn: "p/Base.java", request: .init(newName: "calc", parameters: list([(0, "int", "total", "")])))
        XCTAssertNil(plan.blockingError)
        let result = try apply(plan)
        XCTAssertTrue(try XCTUnwrap(result["p/Base.java"]).contains("calc(int total) { return total + 1; }"))
        XCTAssertTrue(try XCTUnwrap(result["p/Same.java"]).contains("calc(int total) { return total * 2; }"))
        XCTAssertNil(result["p/Other.java"], "an override with its own parameter name is left alone")
    }

    func testRemovingAParameterThatIsStillUsedWarns() async throws {
        try add("p/T.java", """
        package p;
        class T {
            int €run(int a, int b) { return a + b; }
            int use() { return run(1, 2); }
        }
        """)
        let plan = try await plan(request: .init(newName: "run", parameters: list([(0, "int", "a", "")])))
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(plan.warnings.contains { $0.contains("still used") && $0.contains("b") }, "\(plan.warnings)")
        XCTAssertTrue(try XCTUnwrap(apply(plan)["p/T.java"]).contains("run(1);"))
    }

    func testConstructorCallsThisAndSuperFollow() async throws {
        try add("p/Box.java", """
        package p;
        public class Box {
            final int w;
            public €Box(int w) { this.w = w; }
            public Box() { this(1); }
        }
        """)
        try add("p/Big.java", """
        package p;
        public class Big extends Box {
            Big() { super(5); }
            static Box make() { return new Box(7); }
        }
        """)
        let plan = try await plan(caretIn: "p/Box.java", request: .init(newName: "Box", parameters: list([
            (0, "int", "w", ""), (nil, "int", "h", "0")
        ])))
        XCTAssertNil(plan.blockingError)
        let result = try apply(plan)
        let box = try XCTUnwrap(result["p/Box.java"])
        XCTAssertTrue(box.contains("public Box(int w, int h)"), box)
        XCTAssertTrue(box.contains("this(1, 0);"), box)
        let big = try XCTUnwrap(result["p/Big.java"])
        XCTAssertTrue(big.contains("super(5, 0);"), big)
        XCTAssertTrue(big.contains("new Box(7, 0)"), big)
    }

    func testConstructorKeepsItsClassName() async throws {
        try add("p/Box.java", "package p; public class Box { public €Box(int w) {} }")
        let plan = try await plan(request: .init(newName: "Crate", parameters: list([(0, "int", "w", "")])))
        XCTAssertNotNil(plan.blockingError)
    }

    func testVarargsStaysLastAndTheArgumentsFollowIt() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €log(String fmt, Object... rest) {}
            void use() { log("a"); log("a", 1, 2); }
        }
        """)
        let plan = try await plan(request: .init(newName: "log", parameters: list([
            (nil, "int", "level", "0"), (0, "String", "fmt", ""), (1, "Object...", "rest", "")
        ])))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void log(int level, String fmt, Object... rest)"), text)
        XCTAssertTrue(text.contains("log(0, \"a\"); log(0, \"a\", 1, 2);"), text)
        XCTAssertNotNil(JavaSignatureChange.problem(in: list([(1, "Object...", "rest", ""), (0, "String", "fmt", "")]), oldCount: 2))
    }

    func testAMethodReferenceBecomesALambdaOfTheOldShape() async throws {
        try add("p/T.java", """
        package p;
        import java.util.function.Function;
        class T {
            static int €twice(int x) { return x * 2; }
            Function<Integer, Integer> f = T::twice;
        }
        """)
        let plan = try await plan(request: .init(newName: "twice", parameters: list([
            (0, "int", "x", ""), (nil, "int", "y", "0")
        ])))
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(plan.warnings.contains { $0.contains("method reference") }, "\(plan.warnings)")
        XCTAssertTrue(try XCTUnwrap(apply(plan)["p/T.java"]).contains("(arg0) -> T.twice(arg0, 0)"))
    }

    func testJavadocParamTagsFollowTheList() async throws {
        try add("p/T.java", """
        package p;
        class T {
            /**
             * Runs.
             * @param a the first
             * @param b the second
             * @return nothing
             */
            void €run(int a, int b) {}
        }
        """)
        let plan = try await plan(request: .init(newName: "run", parameters: list([
            (1, "int", "b", ""), (nil, "int", "c", "0"), (0, "int", "first", "")
        ])))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void run(int b, int c, int first)"), text)
        let tags = text.components(separatedBy: "\n").filter { $0.contains("@param") }.map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(tags, ["* @param b the second", "* @param c", "* @param first the first"], text)
        XCTAssertTrue(text.contains("@return nothing"))
    }

    func testMultiLineArgumentListsKeepTheirBreaks() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a, int b) {}
            void use() {
                run(
                    1,
                    2
                );
            }
        }
        """)
        let plan = try await plan(request: .init(newName: "run", parameters: list([(1, "int", "b", ""), (0, "int", "a", "")])))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("run(\n        2,\n        1\n    );") || text.contains("run(\n            2,\n            1\n        );"), text)
    }

    func testNewSignatureThatCollidesWithAnOverloadWarns() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a, String b) {}
            void run(String b, int a) {}
        }
        """)
        let plan = try await plan(request: .init(newName: "run", parameters: list([(1, "String", "b", ""), (0, "int", "a", "")])))
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(plan.warnings.contains { $0.contains("already declares") }, "\(plan.warnings)")
    }

    func testParameterListProblems() {
        XCTAssertNil(JavaSignatureChange.problem(in: list([(0, "int", "a", "")]), oldCount: 1))
        XCTAssertNotNil(JavaSignatureChange.problem(in: list([(0, "int", "a", ""), (nil, "int", "a", "0")]), oldCount: 1), "duplicate")
        XCTAssertNotNil(JavaSignatureChange.problem(in: list([(nil, "int", "x", "")]), oldCount: 0), "no call-site value")
        XCTAssertNotNil(JavaSignatureChange.problem(in: list([(nil, "", "x", "1")]), oldCount: 0), "no type")
        XCTAssertNotNil(JavaSignatureChange.problem(in: list([(nil, "int", "1x", "1")]), oldCount: 0), "bad name")
        XCTAssertNotNil(JavaSignatureChange.problem(in: list([(3, "int", "a", "")]), oldCount: 1), "index out of range")
        XCTAssertNil(JavaSignatureChange.problem(in: list([(nil, "int...", "xs", "")]), oldCount: 0), "varargs needs no value")
    }

    func testEnumConstantArgumentsFollowTheConstructor() async throws {
        try add("p/Level.java", """
        package p;
        public enum Level {
            LOW(1), HIGH(2);
            private final int v;
            €Level(int v) { this.v = v; }
        }
        """)
        let plan = try await plan(request: .init(newName: "Level", parameters: list([
            (0, "int", "v", ""), (nil, "int", "w", "0")
        ])))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/Level.java"])
        XCTAssertTrue(text.contains("Level(int v, int w)"), text)
        XCTAssertTrue(text.contains("LOW(1, 0), HIGH(2, 0)"), text)
    }

    func testAnEnumConstantWithoutParenthesesGetsThemForANewParameter() async throws {
        try add("p/Mode.java", """
        package p;
        public enum Mode {
            ON, OFF;
            €Mode() {}
        }
        """)
        let plan = try await plan(request: .init(newName: "Mode", parameters: list([(nil, "int", "level", "3")])))
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/Mode.java"])
        XCTAssertTrue(text.contains("ON(3), OFF(3)"), text)
    }

    // MARK: - Through the provider

    func testSuggestedParametersListTheCurrentSignatureEvenFromACall() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void run(List<String> names /* who */, int[] counts) {}
            void use() { €run(null, null); }
        }
        """)
        let environment = try await fixture.build()
        let caret = try XCTUnwrap(markerOffsets["p/T.java"])
        let result = await JavaChangeSignature.suggestedParameters(
            source: try XCTUnwrap(fixture.sources["p/T.java"]), caretOffset: caret, url: fixture.url("p/T.java"), environment: environment
        )
        let suggested = try XCTUnwrap(result)
        XCTAssertEqual(suggested["newName"], "run")
        let parameters = try XCTUnwrap(JavaSignatureChange.parameters(fromJSON: suggested["parameters"]))
        XCTAssertEqual(parameters, [
            JavaSignatureParameter(oldIndex: 0, type: "List<String>", name: "names"),
            JavaSignatureParameter(oldIndex: 1, type: "int[]", name: "counts")
        ])
    }

    private func providerPlan(caretIn file: String, parameters: [String: String]) async throws -> WorkspaceEditPlan {
        let environment = try await fixture.build()
        let provider = JavaRefactoringProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([fixture.root])
        let source = try XCTUnwrap(fixture.sources[file])
        let position = JavaNavigationText.position(utf16Offset: try XCTUnwrap(markerOffsets[file]), in: source)
        let document = Document(
            url: fixture.url(file), displayName: file,
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        let context = RefactoringContext(document: document, cursor: document.cursor, selection: document.selection)
        return try await provider.plan(.changeSignature, context: context, parameters: parameters)
    }

    func testTheProviderReadsTheParametersJSON() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a, String b) {}
            void use() { run(1, "x"); }
        }
        """)
        let json = JavaSignatureChange.json(list([(1, "String", "b", ""), (0, "int", "a", ""), (nil, "long", "id", "0L")]))
        let plan = try await providerPlan(caretIn: "p/T.java", parameters: ["newName": "run", "parameters": json])
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void run(String b, int a, long id)"), text)
        XCTAssertTrue(text.contains("run(\"x\", 1, 0L);"), text)
    }

    func testTheProviderStillReadsTheLegacyKeys() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a) {}
            void use() { run(1); }
        }
        """)
        let plan = try await providerPlan(caretIn: "p/T.java", parameters: [
            "newName": "run", "addParameterType": "int", "addParameterName": "flags", "addParameterDefault": "0"
        ])
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("void run(int a, int flags)") && text.contains("run(1, 0);"), text)
    }

    func testTheProviderRefusesParametersItCannotRead() async throws {
        try add("p/T.java", "package p; class T { void €run(int a) {} }")
        let plan = try await providerPlan(caretIn: "p/T.java", parameters: ["newName": "run", "parameters": "not json"])
        XCTAssertNotNil(plan.blockingError)
        XCTAssertTrue(plan.entries.isEmpty)
    }

    func testTheProviderReadsTheHeaderKeys() async throws {
        try add("p/T.java", """
        package p;
        class T {
            void €run(int a) {}
        }
        """)
        let json = JavaSignatureChange.json(list([(0, "int", "a", "")]))
        let plan = try await providerPlan(caretIn: "p/T.java", parameters: [
            "newName": "run", "parameters": json, "returnType": "long", "visibility": "public",
            "thrownTypes": JavaSignatureChange.jsonStrings(["java.io.IOException"]),
        ])
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(try XCTUnwrap(apply(plan)["p/T.java"]).contains("public long run(int a) throws java.io.IOException {}"))
    }

    func testTheProviderReadsTheDelegateKey() async throws {
        try add("p/T.java", """
        package p;
        class T {
            int €run(int a) { return a; }
            int use() { return run(1); }
        }
        """)
        let json = JavaSignatureChange.json(list([(0, "int", "a", ""), (nil, "int", "b", "0")]))
        let plan = try await providerPlan(caretIn: "p/T.java", parameters: ["newName": "run", "parameters": json, "delegate": "true"])
        XCTAssertNil(plan.blockingError)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("return run(a, 0);") && text.contains("return run(1);"), text)
    }

    func testTheProviderRefusesAThrowsListItCannotRead() async throws {
        try add("p/T.java", "package p; class T { void €run(int a) {} }")
        let json = JavaSignatureChange.json(list([(0, "int", "a", "")]))
        let plan = try await providerPlan(caretIn: "p/T.java", parameters: ["newName": "run", "parameters": json, "thrownTypes": "nope"])
        XCTAssertNotNil(plan.blockingError)
    }

    func testSuggestedParametersCarryTheCurrentHeader() async throws {
        try add("p/T.java", """
        package p;
        public class T {
            protected String €name() throws java.io.IOException, InterruptedException { return ""; }
        }
        """)
        let environment = try await fixture.build()
        let result = await JavaChangeSignature.suggestedParameters(
            source: try XCTUnwrap(fixture.sources["p/T.java"]), caretOffset: try XCTUnwrap(markerOffsets["p/T.java"]),
            url: fixture.url("p/T.java"), environment: environment)
        let suggested = try XCTUnwrap(result)
        XCTAssertEqual(suggested["returnType"], "String")
        XCTAssertEqual(suggested["visibility"], "protected")
        XCTAssertEqual(JavaSignatureChange.strings(fromJSON: suggested["thrownTypes"]), ["java.io.IOException", "InterruptedException"])
        XCTAssertEqual(suggested["isConstructor"], "false")
        XCTAssertEqual(suggested["interfaceMember"], "false")
        XCTAssertEqual(suggested["familySize"], "1")
    }

    // MARK: - Helpers

    private func add(_ name: String, _ marked: String) throws {
        if let marker = marked.range(of: "€") {
            markerOffsets[name] = marked.utf16.distance(from: marked.utf16.startIndex, to: marker.lowerBound.samePosition(in: marked.utf16)!)
        }
        try fixture.add(name, marked)
    }

    private func plan(
        caretIn file: String? = nil, request: JavaChangeSignature.Request
    ) async throws -> WorkspaceEditPlan {
        let environment = try await fixture.build()
        let caretFile = file ?? markerOffsets.keys.sorted().first!
        let caret = try XCTUnwrap(markerOffsets[caretFile])
        return await JavaChangeSignature.plan(
            source: try XCTUnwrap(fixture.sources[caretFile]), caretOffset: caret, url: fixture.url(caretFile),
            request: request, index: environment.index, candidates: JavaTextScanCandidateSource(),
            roots: [fixture.root], environment: environment, isReadOnly: { _ in false }
        )
    }

    private func apply(_ plan: WorkspaceEditPlan) throws -> [String: String] {
        let edit = plan.workspaceEdit()
        var result: [String: String] = [:]
        for url in edit.changes.keys {
            var text = try String(contentsOf: url, encoding: .utf8) as NSString
            for change in edit.orderedEdits(for: url) {
                let length = change.range.end.utf16Offset - change.range.start.utf16Offset
                text = text.replacingCharacters(
                    in: NSRange(location: change.range.start.utf16Offset, length: length), with: change.replacement
                ) as NSString
            }
            let prefix = fixture.root.standardizedFileURL.path + "/"
            result[url.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "")] = text as String
        }
        return result
    }
}
