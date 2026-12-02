import XCTest
@testable import JavaIntelligence

/// `missing-return-statement` must agree with javac's "can complete normally" rule (JLS 14.22): it reports where
/// javac does, and stays silent wherever the analysis cannot be sure javac would.
final class JavaMissingReturnInspectionTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/proj/T.java")

    private func findings(_ source: String, file: StaticString = #filePath, line: UInt = #line) throws -> [JavaInspection] {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source), file: file, line: line)
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: JavaIndex()), "source must parse", file: file, line: line)
        return JavaInspectionRunner.runFlow(context: context, enabled: [.missingReturnStatement])
    }

    private func report(_ body: String, result: String = "int", members: String = "", file: StaticString = #filePath, line: UInt = #line) throws -> [JavaInspection] {
        try findings("class T {\n\(members)\n    \(result) f(int n, String s) {\n\(body)\n    }\n}\n", file: file, line: line)
    }

    // MARK: Reported, as javac does

    func testReportsABodyThatFallsOffTheEnd() throws {
        let found = try report("        int x = n;")
        XCTAssertEqual(found.map(\.id), ["missing-return-statement"])
        XCTAssertEqual(found.first?.severity, .error)
    }

    func testReportsAtTheClosingBrace() throws {
        let source = "class T {\n    int f() {\n        int x = 1;\n    }\n}\n"
        let found = try findings(source)
        let brace = try XCTUnwrap(found.first)
        let offset = (source as NSString).range(of: "}\n}").location
        XCTAssertEqual(brace.range.start.utf16Offset, offset)
    }

    func testReportsWhenOnlyOneBranchReturns() throws {
        XCTAssertEqual(try report("        if (n > 0) { return 1; }").map(\.id), ["missing-return-statement"])
        XCTAssertEqual(try report("        if (n > 0) { return 1; } else if (n < 0) { return 2; }").map(\.id), ["missing-return-statement"])
    }

    func testIfWithAConstantConditionStillCompletes() throws {
        // javac treats `if` specially: the then-branch of `if (true)` does not make the statement unable to complete.
        XCTAssertEqual(try report("        if (true) { return 1; }").map(\.id), ["missing-return-statement"])
    }

    func testReportsAfterALoopThatCanExit() throws {
        XCTAssertEqual(try report("        while (n > 0) { n--; }").map(\.id), ["missing-return-statement"])
        XCTAssertEqual(try report("        for (int i = 0; i < n; i++) { return i; }").map(\.id), ["missing-return-statement"])
        XCTAssertEqual(try report("        while (true) { if (n > 0) { break; } }").map(\.id), ["missing-return-statement"])
    }

    func testReportsTryWhoseCatchFallsThrough() throws {
        XCTAssertEqual(try report("        try { return 1; } catch (RuntimeException e) { n++; }").map(\.id), ["missing-return-statement"])
    }

    func testReportsOldStyleSwitchWithoutDefault() throws {
        XCTAssertEqual(try report("        switch (n) { case 1: return 1; case 2: return 2; }").map(\.id), ["missing-return-statement"])
    }

    func testReportsInAnAnonymousClassMethodAndAnInterfaceDefault() throws {
        let anonymous = "class T {\n    Object o = new Object() {\n        public String toString() { int x = 1; }\n    };\n}\n"
        XCTAssertEqual(try findings(anonymous).map(\.id), ["missing-return-statement"])
        let defaulted = "interface T {\n    default int f() { int x = 1; }\n}\n"
        XCTAssertEqual(try findings(defaulted).map(\.id), ["missing-return-statement"])
    }

    // MARK: Silent, as javac is

    func testSilentWhenEveryPathReturnsOrThrows() throws {
        XCTAssertEqual(try report("        return n;"), [])
        XCTAssertEqual(try report("        throw new IllegalStateException();"), [])
        XCTAssertEqual(try report("        if (n > 0) { return 1; } else { return 2; }"), [])
        XCTAssertEqual(try report("        if (n > 0) { return 1; }\n        return 2;"), [])
        XCTAssertEqual(try report("        try { return 1; } catch (RuntimeException e) { throw e; }"), [])
        XCTAssertEqual(try report("        try { n++; } finally { return 3; }"), [])
        XCTAssertEqual(try report("        synchronized (this) { return 1; }"), [])
        XCTAssertEqual(try report("        { return 1; }"), [])
    }

    func testSilentForVoidMethodsConstructorsAndAbstractMethods() throws {
        XCTAssertEqual(try report("        int x = n;", result: "void"), [])
        XCTAssertEqual(try findings("class T {\n    T() { int x = 1; }\n}\n"), [])
        XCTAssertEqual(try findings("abstract class T {\n    abstract int f();\n}\n"), [])
        XCTAssertEqual(try findings("interface T {\n    int f();\n}\n"), [])
    }

    func testSilentForEndlessLoops() throws {
        XCTAssertEqual(try report("        while (true) { n++; }"), [])
        XCTAssertEqual(try report("        for (;;) { n++; }"), [])
        XCTAssertEqual(try report("        do { n++; } while (true);"), [])
        XCTAssertEqual(try report("        while (true) { if (n > 0) { return n; } n++; }"), [])
        XCTAssertEqual(try report("        outer: while (true) { while (true) { if (n > 0) { continue outer; } return 1; } }"), [])
    }

    func testSilentForSwitchesThatEveryArmLeaves() throws {
        XCTAssertEqual(try report("        switch (n) { case 1: return 1; default: return 2; }"), [])
        XCTAssertEqual(try report("        switch (n) { case 1 -> { return 1; } default -> { return 2; } }"), [])
        XCTAssertEqual(try report("        switch (n) { case 1 -> throw new RuntimeException(); default -> throw new RuntimeException(); }"), [])
    }

    func testSilentForAPatternSwitchThatJavacRequiresToBeExhaustive() throws {
        let sealedShapes = """
        sealed interface Shape permits Circle, Square {}
        record Circle() implements Shape {}
        record Square() implements Shape {}
        class T {
            int f(Shape shape) {
                switch (shape) {
                    case Circle c -> { return 1; }
                    case Square q -> { return 2; }
                }
            }
        }
        """
        XCTAssertEqual(try findings(sealedShapes), [])
    }

    // MARK: Silent, because the analysis does not fold what javac folds

    func testSilentWhenALoopConditionCouldBeAConstantExpression() throws {
        // `FOREVER` is a constant variable: javac treats `while (FOREVER)` like `while (true)`.
        XCTAssertEqual(try report("        while (FOREVER) { n++; }", members: "    static final boolean FOREVER = true;"), [])
        XCTAssertEqual(try report("        final boolean forever = true;\n        while (forever) { n++; }"), [])
        XCTAssertEqual(try report("        while (1 < 2) { n++; }"), [])
        XCTAssertEqual(try report("        for (; !false; ) { n++; }"), [])
    }

    func testAConditionThatIsCertainlyNotConstantStillReports() throws {
        XCTAssertEqual(try report("        boolean again = n > 0;\n        while (again) { n--; }").map(\.id), ["missing-return-statement"])
        XCTAssertEqual(try report("        while (s.isEmpty()) { n++; }").map(\.id), ["missing-return-statement"])
        XCTAssertEqual(try report("        while (n < 10) { n++; }").map(\.id), ["missing-return-statement"])
    }

    // MARK: Lambdas and broken files

    func testBlockLambdasAreNotJudged() throws {
        let source = "import java.util.function.*;\nclass T {\n    void f() {\n        Supplier<Integer> s = () -> { int x = 1; };\n    }\n}\n"
        XCTAssertEqual(try findings(source), [])
    }

    func testAMethodTheSyntaxErrorTouchesIsSkippedAndTheRestIsStillChecked() throws {
        let source = "class T {\n    int broken() {\n        int x = ;\n    }\n    int fine() {\n        int y = 1;\n    }\n}\n"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(toleratingErrors: source, tree: tree, url: url, index: JavaIndex()))
        let found = JavaInspectionRunner.runFlowSkippingBrokenBodies(context: context, enabled: [.missingReturnStatement])
        XCTAssertEqual(found.count, 1)
        let offset = (source as NSString).range(of: "int y = 1;\n    }").location
        XCTAssertGreaterThan(found.first?.range.start.utf16Offset ?? 0, offset)
    }

    // MARK: Through the whole pipeline

    func testItIsInTheCatalogueAsACompilerIssue() {
        let rule = JavaInspectionRule(code: "missing-return-statement")
        XCTAssertEqual(rule, .missingReturnStatement)
        XCTAssertEqual(rule?.group, .compilerIssues)
        XCTAssertEqual(rule?.defaultSeverity, .error)
        XCTAssertTrue(JavaInspectionRunner.flowRules.contains(.missingReturnStatement))
    }
}
