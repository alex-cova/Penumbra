import XCTest
@testable import JavaIntelligence

/// Flow facts that outlive one method's locals (fields, what a same-file method returns) and flow on a file with a
/// syntax error elsewhere.
final class JavaFlowAcrossMembersTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/proj/T.java")
    private let rules = JavaInspectionRunner.flowRules.subtracting([.unusedAssignment])

    private func findings(_ source: String, file: StaticString = #filePath, line: UInt = #line) throws -> [JavaInspection] {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source), file: file, line: line)
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: JavaIndex()), "must parse cleanly", file: file, line: line)
        return JavaInspectionRunner.runFlow(context: context, enabled: rules)
    }

    private func codes(_ source: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        try findings(source, file: file, line: line).map(\.id).sorted()
    }

    private func clazz(_ members: String) -> String { "class T {\n\(members)\n}\n" }

    // MARK: Fields

    func testAFieldSetToNullThenDereferencedIsAlwaysNull() throws {
        let source = clazz("    String name;\n    void f() {\n        name = null;\n        name.length();\n    }")
        XCTAssertEqual(try codes(source), ["null-dereference"])
        let viaThis = clazz("    String name;\n    void f() {\n        this.name = null;\n        this.name.length();\n    }")
        XCTAssertEqual(try codes(viaThis), ["null-dereference"])
    }

    func testACallForgetsWhatWasKnownAboutFields() throws {
        let source = clazz("    String name;\n    void reset() { name = \"x\"; }\n    void f() {\n        name = null;\n        reset();\n        name.length();\n    }")
        XCTAssertEqual(try codes(source), [], "reset() may have assigned name")
        let withNew = clazz("    String name;\n    void f() {\n        name = null;\n        new Object();\n        name.length();\n    }")
        XCTAssertEqual(try codes(withNew), [], "a constructor can write a field too")
    }

    func testAFieldAssignedInALoopIsNotStillNullAfterIt() throws {
        let source = clazz("    String name;\n    void f(int n) {\n        name = null;\n        for (int i = 0; i < n; i++) { name = \"a\"; }\n        name.length();\n    }")
        XCTAssertEqual(try codes(source), ["nullable-dereference"].filter { _ in false }, "the loop may have run: unknown, not null")
    }

    func testAFieldCheckedForNullIsNarrowedInEachBranch() throws {
        let nonNull = clazz("    String name;\n    void f() {\n        if (name != null) {\n            name.length();\n        }\n    }")
        XCTAssertEqual(try codes(nonNull), [])
        let isNull = clazz("    String name;\n    void f() {\n        if (name == null) {\n            name.length();\n        }\n    }")
        XCTAssertEqual(try codes(isNull), ["null-dereference"], "in the branch where the check found it null")
    }

    func testDoubleCheckedLockingIsNotRedundant() throws {
        let source = clazz("    String name;\n    String get() {\n        if (name == null) {\n            synchronized (this) {\n                if (name == null) {\n                    name = \"x\";\n                }\n            }\n        }\n        return name;\n    }")
        XCTAssertEqual(try codes(source), [], "inside the monitor the field is unknown again")
    }

    func testAVolatileFieldIsNeverTracked() throws {
        let source = clazz("    volatile String name;\n    void f() {\n        name = null;\n        name.length();\n    }")
        XCTAssertEqual(try codes(source), [])
    }

    func testANullTestInAnAssignmentNarrowsTheField() throws {
        let source = clazz("    String entry;\n    String read() { return \"x\"; }\n    int f() {\n        if ((entry = read()) == null) {\n            return 0;\n        }\n        return entry.length();\n    }")
        XCTAssertEqual(try codes(source), [])
    }

    func testATernaryOnAFieldNullCheckNarrowsIt() throws {
        let source = clazz("    private final String maybe;\n    T(Object o) {\n        this.maybe = o instanceof String ? (String) o : null;\n        int n = maybe != null ? maybe.length() : 0;\n    }")
        XCTAssertEqual(try codes(source), [])
    }

    func testALocalOrParameterWithTheFieldsNameIsNotTheField() throws {
        let source = clazz("    String name;\n    void f(String name) {\n        this.name = null;\n        name.length();\n    }")
        XCTAssertEqual(try codes(source), [], "the parameter shadows the field")
    }

    func testAFieldInheritedFromAnUnseenSuperclassIsNeverTracked() throws {
        let source = "class T extends Base {\n    void f() {\n        name = null;\n        name.length();\n    }\n}\n"
        XCTAssertEqual(try codes(source), [], "name may be Base's; a same-named outer scope must not be assumed either")
    }

    func testAFieldOfTheInnerClassWinsOverTheOuterOne() throws {
        let source = clazz("    String name;\n    class Inner {\n        String name;\n        void f() {\n            name = \"x\";\n            name.length();\n        }\n    }")
        XCTAssertEqual(try codes(source), [])
    }

    // MARK: Returns

    func testACallToAPrivateMethodThatReturnsNullIsNullDeref() throws {
        let source = clazz("    private String none() { return null; }\n    void f() {\n        none().length();\n    }")
        XCTAssertEqual(try codes(source), ["null-dereference"])
    }

    func testAResultThatMayBeNullIsAWeakWarningWhenDereferenced() throws {
        let source = clazz("    private String find(String key) {\n        if (key.isEmpty()) return null;\n        return key.trim();\n    }\n    void f() {\n        String s = find(\"a\");\n        s.length();\n    }")
        XCTAssertEqual(try codes(source), ["nullable-dereference"])
        let direct = clazz("    private String find(String key) {\n        if (key.isEmpty()) return null;\n        return key.trim();\n    }\n    void f() {\n        find(\"a\").length();\n    }")
        XCTAssertEqual(try codes(direct), ["nullable-dereference"])
    }

    func testACheckBeforeTheDereferenceKeepsItQuiet() throws {
        let source = clazz("    private String find(String key) {\n        if (key.isEmpty()) return null;\n        return key.trim();\n    }\n    void f() {\n        String s = find(\"a\");\n        if (s != null) s.length();\n    }")
        XCTAssertEqual(try codes(source), [])
    }

    func testAMethodThatCouldBeOverriddenSaysNothing() throws {
        let source = clazz("    String none() { return null; }\n    void f() {\n        none().length();\n    }")
        XCTAssertEqual(try codes(source), [], "a subclass may override it")
        let finalClass = "final class T {\n    String none() { return null; }\n    void f() {\n        none().length();\n    }\n}\n"
        XCTAssertEqual(try codes(finalClass), ["null-dereference"], "a final class cannot be subclassed")
    }

    func testOverloadsOfTheSameArityAreNotGuessed() throws {
        let source = clazz("    private String get(String a) { return null; }\n    private String get(Integer a) { return \"x\"; }\n    void f() {\n        get(\"k\").length();\n    }")
        XCTAssertEqual(try codes(source), [])
    }

    func testAMethodReturningOnlyNewValuesMakesANullCheckRedundant() throws {
        let source = clazz("    private static StringBuilder make() { return new StringBuilder(); }\n    void f() {\n        StringBuilder b = make();\n        if (b == null) { return; }\n    }")
        XCTAssertEqual(try codes(source), ["redundant-null-check"])
    }

    func testAPrimitiveReturnIsNeverNull() throws {
        let source = clazz("    private int none() { return 0; }\n    void f() {\n        int x = none();\n        x++;\n    }")
        XCTAssertEqual(try codes(source), [])
    }

    func testAReturnInsideALambdaIsNotTheMethodsReturn() throws {
        let source = clazz("    private Object make() {\n        Runnable r = () -> { return; };\n        java.util.function.Supplier<Object> s = () -> { return null; };\n        return new Object();\n    }\n    void f() {\n        make().hashCode();\n        Object o = make();\n        if (o == null) { }\n    }")
        XCTAssertEqual(try codes(source), ["redundant-null-check"])
    }

    // MARK: Broken files

    func testFlowStillRunsOnTheMethodsASyntaxErrorDoesNotTouch() async throws {
        let source = """
        class T {
            void good() {
                String s = null;
                s.length();
            }

            void broken() {
                String t = null;
                t.
                @@@
            }
        }
        """
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        XCTAssertTrue(tree.rootNode.hasError)
        let found = await JavaInspectionPipeline.inspect(
            text: source, url: url, tree: tree, index: JavaIndex(), enabled: [.nullDereference], thresholds: .standard
        )
        let lines = found.filter { $0.id == "null-dereference" }.map(\.range.start.line)
        XCTAssertEqual(lines, [3], "the intact method is analysed; the broken one is skipped whole")
    }

    func testABrokenFileReportsNothingInsideTheBrokenBody() async throws {
        let source = "class T {\n    void broken() {\n        String t = null;\n        t.length();\n        int = ;\n    }\n}\n"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        XCTAssertTrue(tree.rootNode.hasError)
        let found = await JavaInspectionPipeline.inspect(
            text: source, url: url, tree: tree, index: JavaIndex(), enabled: [.nullDereference], thresholds: .standard
        )
        XCTAssertTrue(found.filter { $0.id == "null-dereference" }.isEmpty)
    }
}
