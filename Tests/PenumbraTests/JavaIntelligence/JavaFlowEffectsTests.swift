import XCTest
@testable import JavaIntelligence

/// What a call to a method of the same file does to the object's fields, when the method is closed enough to know:
/// the fields it does not write keep what was known, and the ones it writes are known from how it leaves them.
final class JavaFlowEffectsTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/proj/T.java")
    private let rules: Set<JavaInspectionRule> = [.nullDereference, .nullableDereference, .redundantNullCheck]

    private func findings(_ members: String, body: String) throws -> [String] {
        let source = "class T {\n    String cached;\n    String other;\n\(members)\n    int f() {\n\(body)\n        return 0;\n    }\n}\n"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: JavaIndex()))
        return JavaInspectionRunner.runFlow(context: context, enabled: rules).map(\.id).sorted()
    }

    // MARK: What the callee does not touch keeps what is known

    func testAFieldTheCalleeDoesNotWriteIsStillWhatItWas() throws {
        let members = "    private void refresh() { cached = \"x\"; }"
        XCTAssertEqual(try findings(members, body: "        other = null;\n        refresh();\n        other.length();"), ["null-dereference"],
                       "a call used to make every field unknown; this one cannot touch `other`")
    }

    // MARK: What it writes is known from how it leaves it

    func testAFieldTheCalleeAssignsIsKnownAfterwards() throws {
        let members = "    private void refresh() { cached = \"x\"; }"
        XCTAssertEqual(try findings(members, body: "        refresh();\n        if (cached != null) { return 1; }"), ["redundant-null-check"],
                       "refresh() leaves `cached` non-null on every path")
        XCTAssertEqual(try findings(members, body: "        cached = null;\n        refresh();\n        cached.length();"), [])
    }

    func testACalleeThatNullsAFieldMakesItNull() throws {
        let members = "    private void clear() { cached = null; }"
        XCTAssertEqual(try findings(members, body: "        clear();\n        cached.length();"), ["null-dereference"])
    }

    func testAConditionalAssignmentLeavesTheFieldUnknown() throws {
        let members = "    private void maybe(boolean b) { if (b) { cached = \"x\"; } }"
        XCTAssertEqual(try findings(members, body: "        cached = null;\n        maybe(true);\n        cached.length();"), [],
                       "one path writes it and the other does not: nothing is known")
        let both = "    private void both(boolean b) { if (b) { cached = \"x\"; } else { cached = \"y\"; } }"
        XCTAssertEqual(try findings(both, body: "        both(true);\n        if (cached == null) { return 1; }"), ["redundant-null-check"])
    }

    func testTheEffectFollowsCallsBetweenClosedMethods() throws {
        let members = "    private void a() { b(); }\n    private void b() { cached = \"x\"; }"
        XCTAssertEqual(try findings(members, body: "        cached = null;\n        a();\n        if (cached == null) { return 1; }"), ["redundant-null-check"])
    }

    func testAStaticMethodAndAStaticField() throws {
        let members = "    static String shared;\n    private static void init() { shared = \"x\"; }"
        XCTAssertEqual(try findings(members, body: "        init();\n        if (shared == null) { return 1; }"), ["redundant-null-check"])
    }

    func testAParameterThatShadowsTheFieldIsNotAWrite() throws {
        let members = "    private void set(String cached) { cached = \"x\"; }"
        XCTAssertEqual(try findings(members, body: "        this.cached = null;\n        set(\"a\");\n        this.cached.length();"), ["null-dereference"],
                       "the callee assigned its own parameter")
    }

    // MARK: When nothing can be said, every field is forgotten as before

    func testACalleeThatCallsSomethingTheFileDoesNotDefineIsNotSummarised() throws {
        let members = "    private void reload() { cached = \"x\"; System.out.println(\"loaded\"); }"
        XCTAssertEqual(try findings(members, body: "        other = null;\n        reload();\n        other.length();"), [],
                       "println could call back into this object: any field may have changed")
    }

    func testAnOverridableCalleeIsNotSummarised() throws {
        let members = "    void refresh() { cached = \"x\"; }"
        XCTAssertEqual(try findings(members, body: "        other = null;\n        refresh();\n        other.length();"), [],
                       "a subclass may override refresh() with something else")
    }

    func testAssigningThroughAnythingThatCouldAliasTheObjectIsNotSummarised() throws {
        let viaOther = "    private void wipe(T o) { o.other = \"y\"; }"
        XCTAssertEqual(try findings(viaOther, body: "        other = null;\n        wipe(this);\n        other.length();"), [], "`o` may be this")
        let viaArray = "    private void fill(String[] a) { a[0] = \"y\"; }"
        XCTAssertEqual(try findings(viaArray, body: "        other = null;\n        fill(null);\n        other.length();"), [])
    }

    func testSynchronizationAndObjectCreationAndLambdasAreNotSummarised() throws {
        for callee in [
            "    private void c() { synchronized (this) { cached = \"x\"; } }",
            "    private void c() { Object o = new Object(); cached = \"x\"; }",
            "    private void c() { Runnable r = () -> { }; cached = \"x\"; }",
        ] {
            XCTAssertEqual(try findings(callee, body: "        other = null;\n        c();\n        other.length();"), [], callee)
        }
    }

    func testARecursiveCalleeHasNoSummaryAndDoesNotHang() throws {
        let members = "    private void spin(int n) { if (n > 0) { spin(n - 1); } cached = \"x\"; }"
        XCTAssertEqual(try findings(members, body: "        other = null;\n        spin(3);\n        other.length();"), [])
    }

    func testAReturnInsideTryFinallyIsNotSummarised() throws {
        let members = "    private void m(boolean b) { try { if (b) { return; } cached = \"x\"; } finally { other = \"y\"; } }"
        XCTAssertEqual(try findings(members, body: "        other = null;\n        m(true);\n        other.length();"), [],
                       "cleanup the analysis does not see runs after the return")
    }

    func testAnAnnotatedNonNullFieldSurvivesACalleeThatLeavesItUnknown() throws {
        let members = "    @NonNull String label = \"a\";\n    private void reset(boolean b) { if (b) { label = \"b\"; } }"
        XCTAssertEqual(try findings(members, body: "        reset(true);\n        label.length();"), [])
    }
}
