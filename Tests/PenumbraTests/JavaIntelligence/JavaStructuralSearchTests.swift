import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaStructuralSearchTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/proj/T.java")

    private func found(
        _ pattern: String, in source: String, _ variables: [JavaStructuralVariable] = [], file: StaticString = #filePath, line: UInt = #line
    ) throws -> [String] {
        try JavaStructuralSearch.matches(of: JavaStructuralQuery(pattern: pattern, variables: variables), in: source, url: url)
            .map(\.matchedText)
    }

    private func body(_ statements: String) -> String {
        "class T {\n    void f() {\n        \(statements)\n    }\n}\n"
    }

    // MARK: - Expressions

    func testAnExpressionMatchesWhateverTheVariablesStandFor() throws {
        let source = body("a.equals(b); foo().equals(\"x\"); a.equalsIgnoreCase(b); new X().equals(y.z);")
        XCTAssertEqual(try found("$x$.equals($y$)", in: source), ["a.equals(b)", "foo().equals(\"x\")", "new X().equals(y.z)"])
    }

    func testFormattingAndCommentsDoNotMatter() throws {
        let source = body("int r = x/*c*/ +\n            y;")
        XCTAssertEqual(try found("$a$ + $b$", in: source).count, 1)
    }

    func testAVariableUsedTwiceNeedsTheSameCodeBothTimes() throws {
        let source = body("if (a == a) {} if (a == b) {} if (f(1) == f( 1 )) {} int x = p.q() + p.q(); int y = p.q() + p.r();")
        XCTAssertEqual(try found("$x$ == $x$", in: source), ["a == a", "f(1) == f( 1 )"])
        XCTAssertEqual(try found("$x$.q() + $x$.q()", in: source), ["p.q() + p.q()"])
    }

    func testBindingsAreTheMatchedCode() throws {
        let matches = try JavaStructuralSearch.matches(
            of: JavaStructuralQuery(pattern: "$x$.equals($y$)"), in: body("this.name.equals(other);"), url: url
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].bindings, ["x": "this.name", "y": "other"])
        XCTAssertEqual(matches[0].line, 2)
        XCTAssertEqual(matches[0].lineText.trimmingCharacters(in: .whitespaces), "this.name.equals(other);")
    }

    func testACallWithoutAQualifierFindsQualifiedCallsToo() throws {
        XCTAssertEqual(try found("foo($a$)", in: body("foo(1); bar.foo(2); foo(1, 2); baz(3);")), ["foo(1)", "bar.foo(2)"])
    }

    func testAnArgumentCountLetsAVariableTakeSeveral() throws {
        let source = body("foo(); foo(1); foo(1, 2, 3);")
        XCTAssertEqual(try found("foo($a$)", in: source), ["foo(1)"], "one, by default")
        XCTAssertEqual(try found("foo($a$)", in: source, [.init(name: "a", minCount: 0, maxCount: nil)]), ["foo()", "foo(1)", "foo(1, 2, 3)"])
        XCTAssertEqual(try found("foo($a$)", in: source, [.init(name: "a", minCount: 2, maxCount: 3)]), ["foo(1, 2, 3)"])
        XCTAssertEqual(try found("foo($a$, $rest$)", in: source, [.init(name: "rest", minCount: 0, maxCount: nil)]), ["foo(1)", "foo(1, 2, 3)"])
        let matches = try JavaStructuralSearch.matches(
            of: JavaStructuralQuery(pattern: "foo($a$, $rest$)", variables: [.init(name: "rest", minCount: 0, maxCount: nil)]),
            in: source, url: url
        )
        XCTAssertEqual(matches.last?.bindings, ["a": "1", "rest": "2, 3"])
    }

    func testATextPatternLimitsWhatAVariableMatches() throws {
        let source = body("a.equals(\"x\"); a.equals(b); a.equals(null);")
        XCTAssertEqual(try found("$x$.equals($y$)", in: source, [.init(name: "y", textPattern: "\".*\"")]), ["a.equals(\"x\")"])
        XCTAssertEqual(
            try found("$x$.equals($y$)", in: source, [.init(name: "y", textPattern: "null|\".*\"", negatesTextPattern: true)]),
            ["a.equals(b)"]
        )
    }

    func testNameAndLiteralPatternsAreExact() throws {
        XCTAssertEqual(try found("\"abc\"", in: body("String s = \"abc\" + \"abcd\";")), ["\"abc\""])
        XCTAssertEqual(try found("Math.max($a$, 0)", in: body("int a = Math.max(x, 0); int b = Math.max(x, 1);")), ["Math.max(x, 0)"])
    }

    // MARK: - Statements

    func testStatementsMatchInsideBlocksAndCountsLetABodyBeAnyLength() throws {
        let source = body("if (a) { b(); } if (x) { y(); z(); } if (p) { } else { q(); }")
        XCTAssertEqual(try found("if ($c$) { $st$; }", in: source), ["if (a) { b(); }"], "one statement, by default")
        XCTAssertEqual(
            try found("if ($c$) { $st$; }", in: source, [.init(name: "st", minCount: 0, maxCount: nil)]),
            ["if (a) { b(); }", "if (x) { y(); z(); }"], "an if with an else is another statement"
        )
    }

    func testARunOfStatementsMatchesWhereverItSits() throws {
        let swap = "int $t$ = $a$; $a$ = $b$; $b$ = $t$;"
        let source = body("int tmp = x; x = y; y = tmp; int u = 1; u = 2;")
        XCTAssertEqual(try found(swap, in: source), ["int tmp = x; x = y; y = tmp;"])
        XCTAssertEqual(try found(swap, in: body("int tmp = x; x = y; y = other;")), [], "$b$ = $t$ needs the same $t$")
    }

    func testALoopWithAnyBody() throws {
        let source = body("for (int i = 0; i < n; i++) { f(i); g(i); } for (int j = 0; j < m; j += 2) { }")
        XCTAssertEqual(
            try found("for (int $i$ = 0; $i$ < $n$; $i$++) { $st$; }", in: source, [.init(name: "st", minCount: 0, maxCount: nil)]),
            ["for (int i = 0; i < n; i++) { f(i); g(i); }"]
        )
    }

    func testAStatementPatternIsNotAnExpressionPattern() throws {
        let source = body("foo(1); int x = foo(2);")
        XCTAssertEqual(try found("foo($a$);", in: source), ["foo(1);"])
        XCTAssertEqual(try found("foo($a$)", in: source), ["foo(1)", "foo(2)"])
    }

    func testReturnAndThrowStatements() throws {
        XCTAssertEqual(try found("return $x$;", in: "class T {\n int f() { if (a) { return 1; } return g(); }\n}"), ["return 1;", "return g();"])
    }

    // MARK: - Declarations

    private let members = """
    class T {
        private int count = 3;
        private String name;
        protected int other;
        public void run() { go(); }
        public static int twice(int x) { return x * 2; }
        void hidden() {}
    }
    """

    func testFieldsMatchWithOrWithoutAnInitializer() throws {
        XCTAssertEqual(try found("private $T$ $f$;", in: members), ["private int count = 3;", "private String name;"])
        XCTAssertEqual(try found("private int $f$ = 3;", in: members), ["private int count = 3;"])
    }

    func testMethodsMatchWhateverModifiersTheyHaveBeyondThePatterns() throws {
        let any = [JavaStructuralVariable(name: "st", minCount: 0, maxCount: nil)]
        XCTAssertEqual(
            try found("public $T$ $m$($Type$ $p$) { $st$; }", in: members, any + [.init(name: "p", minCount: 0, maxCount: nil)]),
            ["public void run() { go(); }", "public static int twice(int x) { return x * 2; }"]
        )
        XCTAssertEqual(try found("public static $T$ $m$($Type$ $p$) { $st$; }", in: members, any + [.init(name: "p", minCount: 0, maxCount: nil)]),
                       ["public static int twice(int x) { return x * 2; }"])
    }

    func testAParameterWithItsOwnCountStandsForAnyParameters() throws {
        let source = "class T {\n void a() {}\n void b(int x) {}\n void c(int x, String y) {}\n}"
        XCTAssertEqual(try found("void $m$($Type$ $p$) {}", in: source), ["void b(int x) {}"], "one parameter, by default")
        XCTAssertEqual(
            try found("void $m$($Type$ $p$) {}", in: source, [.init(name: "p", minCount: 0, maxCount: nil)]),
            ["void a() {}", "void b(int x) {}", "void c(int x, String y) {}"]
        )
    }

    func testTypeDeclarationsAndTheirSupertypes() throws {
        let source = """
        class A {}
        class B extends Base implements Runnable, Comparable<B> { public void run() {} }
        interface I {}
        class C implements Runnable {}
        """
        XCTAssertEqual(try found("class $C$ {}", in: source).count, 3, "an empty class body asks for nothing")
        XCTAssertEqual(try found("class $C$ extends Base {}", in: source).count, 1)
        XCTAssertEqual(try found("class $C$ implements Runnable {}", in: source).count, 2, "Runnable among others counts")
        XCTAssertEqual(try found("interface $I$ {}", in: source).count, 1)
    }

    func testAClassPatternNeedsItsMembers() throws {
        let source = "class A { void run() { go(); } }\nclass B { void walk() {} }"
        XCTAssertEqual(
            try found("class $C$ { void run() { $st$; } }", in: source, [.init(name: "st", minCount: 0, maxCount: nil)]).count, 1
        )
    }

    // MARK: - Types

    func testTypesMatchWithTheirArguments() throws {
        let source = "class T { List<String> a; List<Map<String, Integer>> b; Set<String> c; List raw; }"
        XCTAssertEqual(try found("List<$T$>", in: source), ["List<String>", "List<Map<String, Integer>>"])
        XCTAssertEqual(try found("List<String>", in: source), ["List<String>"])
    }

    func testARawTypeInThePatternMatchesAParameterizedOneInTheSource() throws {
        XCTAssertEqual(try found("new ArrayList()", in: body("Object a = new ArrayList<String>(); Object b = new LinkedList<String>();")), ["new ArrayList<String>()"])
    }

    // MARK: - Reading the pattern

    func testThePatternIsReadAsTheKindOfCodeItIs() throws {
        XCTAssertEqual(try JavaStructuralSearch.analyze("$x$.equals($y$)").kind, "expression")
        XCTAssertEqual(try JavaStructuralSearch.analyze("if ($c$) { $st$; }").kind, "statements")
        XCTAssertEqual(try JavaStructuralSearch.analyze("foo($a$);").kind, "statements")
        XCTAssertEqual(try JavaStructuralSearch.analyze("int $x$ = 0;").kind, "statements", "a local")
        XCTAssertEqual(try JavaStructuralSearch.analyze("final int $x$ = 0;").kind, "statements", "final is fine on a local")
        XCTAssertEqual(try JavaStructuralSearch.analyze("private $T$ $f$;").kind, "class members", "an access modifier makes it a member")
        XCTAssertEqual(try JavaStructuralSearch.analyze("@Override public String toString() { return $x$; }").kind, "class members")
        XCTAssertEqual(try JavaStructuralSearch.analyze("synchronized ($o$) { $st$; }").kind, "statements", "a synchronized block")
        XCTAssertEqual(try JavaStructuralSearch.analyze("public void $m$() {}").kind, "class members")
        XCTAssertEqual(try JavaStructuralSearch.analyze("class $C$ {}").kind, "type declaration")
        XCTAssertEqual(try JavaStructuralSearch.analyze("List<$T$>").kind, "type")
        XCTAssertEqual(try JavaStructuralSearch.analyze("$a$ + $b$ + $a$").variables, ["a", "b"])
    }

    func testABadPatternSaysSo() {
        XCTAssertThrowsError(try JavaStructuralSearch.analyze("   ")) { XCTAssertEqual($0 as? JavaStructuralError, .emptyPattern) }
        XCTAssertThrowsError(try JavaStructuralSearch.analyze("foo(")) { XCTAssertTrue("\($0)".contains("invalidPattern")) }
        XCTAssertThrowsError(try JavaStructuralSearch.matches(
            of: JavaStructuralQuery(pattern: "$x$", variables: [.init(name: "x", textPattern: "(")]), in: "class T {}", url: url
        )) { XCTAssertEqual($0 as? JavaStructuralError, .invalidRegularExpression(variable: "x")) }
    }

    // MARK: - Searching files

    private func scratchFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ssr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testSearchReadsFilesAndPrefersUnsavedBuffers() async throws {
        let folder = try scratchFolder()
        let a = folder.appendingPathComponent("A.java")
        let b = folder.appendingPathComponent("B.java")
        let c = folder.appendingPathComponent("C.java")
        try body("x.equals(y);").write(to: a, atomically: true, encoding: .utf8)
        try body("nothing();").write(to: b, atomically: true, encoding: .utf8)
        try body("p.equals(q);").write(to: c, atomically: true, encoding: .utf8)
        let files = JavaStructuralSearch.javaFiles(under: [folder])
        XCTAssertEqual(files.map(\.lastPathComponent), ["A.java", "B.java", "C.java"])

        let unsaved = body("m.equals(n); m.equals(o);")
        let result = try await JavaStructuralSearch.search(
            JavaStructuralQuery(pattern: "$x$.equals($y$)"), in: files,
            textProvider: { $0.lastPathComponent == "B.java" ? unsaved : nil }
        )
        XCTAssertEqual(result.matches.map { "\($0.url.lastPathComponent):\($0.matchedText)" },
                       ["A.java:x.equals(y)", "B.java:m.equals(n)", "B.java:m.equals(o)", "C.java:p.equals(q)"])
        XCTAssertEqual(result.filesSearched, 3)
        XCTAssertFalse(result.isTruncated)
    }

    func testSearchStopsAtTheLimit() async throws {
        let folder = try scratchFolder()
        for index in 0..<20 {
            try body("a.equals(b); c.equals(d);").write(to: folder.appendingPathComponent("F\(index).java"), atomically: true, encoding: .utf8)
        }
        let result = try await JavaStructuralSearch.search(
            JavaStructuralQuery(pattern: "$x$.equals($y$)"), in: JavaStructuralSearch.javaFiles(under: [folder]), limit: 7
        )
        XCTAssertEqual(result.matches.count, 7)
        XCTAssertTrue(result.isTruncated)
    }

    func testAFileThatLacksAnIdentifierOfThePatternIsNotEvenParsed() async throws {
        let folder = try scratchFolder()
        try body("a.equals(b);").write(to: folder.appendingPathComponent("A.java"), atomically: true, encoding: .utf8)
        let result = try await JavaStructuralSearch.search(
            JavaStructuralQuery(pattern: "$x$.compareTo($y$)"), in: JavaStructuralSearch.javaFiles(under: [folder])
        )
        XCTAssertTrue(result.matches.isEmpty)
        XCTAssertEqual(result.filesSearched, 1, "read, counted, and skipped by its text")
    }

    // MARK: - Replace

    private func replaced(
        _ pattern: String, with replacement: String, in source: String, _ variables: [JavaStructuralVariable] = []
    ) async throws -> (text: String, plan: WorkspaceEditPlan) {
        let query = JavaStructuralQuery(pattern: pattern, replacement: replacement, variables: variables)
        let matches = try JavaStructuralSearch.matches(of: query, in: source, url: url)
        let plan = try await JavaStructuralSearch.replacementPlan(for: matches, query: query, textProvider: { _ in source })
        let edit = plan.workspaceEdit()
        return (try WorkspaceEdit.apply(edit.changes[url.standardizedFileURL] ?? [], to: source), plan)
    }

    func testReplacingWritesTheBoundCodeIntoTheTemplate() async throws {
        let (text, plan) = try await replaced("$x$.equals($y$)", with: "java.util.Objects.equals($x$, $y$)", in: body("if (a.equals(b)) { c(d.name.equals(e)); }"))
        XCTAssertEqual(plan.entries.count, 2)
        XCTAssertTrue(text.contains("if (java.util.Objects.equals(a, b)) { c(java.util.Objects.equals(d.name, e)); }"), text)
    }

    func testAMatchInsideAnotherIsLeftToTheOuterOne() async throws {
        let (text, _) = try await replaced("$x$.equals($y$)", with: "same($x$, $y$)", in: body("a.equals(b.equals(c));"))
        XCTAssertTrue(text.contains("same(a, b.equals(c))"), text)
    }

    func testReplacingStatementsAndLists() async throws {
        var (text, _) = try await replaced("$a$++;", with: "$a$ += 1;", in: body("count++; other(); total++;"))
        XCTAssertTrue(text.contains("count += 1; other(); total += 1;"), text)
        (text, _) = try await replaced("log($args$);", with: "logger.info($args$);", in: body("log(\"a\", 1, 2);"), [.init(name: "args", minCount: 0, maxCount: nil)])
        XCTAssertTrue(text.contains("logger.info(\"a\", 1, 2);"), text)
    }

    func testAMultiLineReplacementKeepsTheIndentOfTheLine() async throws {
        let (text, _) = try await replaced("check($c$);", with: "if (!($c$)) {\n    fail();\n}", in: body("check(x > 0);"))
        XCTAssertTrue(text.contains("        if (!(x > 0)) {\n            fail();\n        }"), text)
    }

    func testAReplacementThatIsNotValidIsRefusedBeforeAnythingChanges() async throws {
        let source = body("a.equals(b);")
        for (pattern, replacement) in [("$x$.equals($y$)", "same($x$, $z$)"), ("$x$.equals($y$)", "same($x$, "), ("$x$.equals($y$)", "if ($x$) { }"), ("$x$.equals($y$);", "same($x$, $y$)")] {
            let query = JavaStructuralQuery(pattern: pattern, replacement: replacement)
            XCTAssertThrowsError(try JavaStructuralSearch.validateReplacement(of: query), "\(replacement)")
        }
        _ = source
    }

    func testAFileThatChangedSinceTheSearchIsSkippedWithAWarning() async throws {
        let original = body("a.equals(b);")
        let query = JavaStructuralQuery(pattern: "$x$.equals($y$)", replacement: "same($x$, $y$)")
        let matches = try JavaStructuralSearch.matches(of: query, in: original, url: url)
        let edited = body("          q.equals(r);   // moved things")
        let plan = try await JavaStructuralSearch.replacementPlan(for: matches, query: query, textProvider: { _ in edited })
        XCTAssertTrue(plan.entries.isEmpty)
        XCTAssertTrue(plan.warnings.contains { $0.contains("changed since the search") }, "\(plan.warnings)")
    }
}
