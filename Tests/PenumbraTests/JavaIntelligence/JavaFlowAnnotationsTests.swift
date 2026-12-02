import XCTest
@testable import JavaIntelligence

/// Nullness annotations and the null-check contracts as the flow analysis reads them: the author's promise is the
/// starting point, not a guess from the code.
final class JavaFlowAnnotationsTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/proj/T.java")
    private let rules: Set<JavaInspectionRule> = [.nullDereference, .nullableDereference, .redundantNullCheck]

    private func findings(_ source: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source), file: file, line: line)
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: JavaIndex()), file: file, line: line)
        return JavaInspectionRunner.runFlow(context: context, enabled: rules).map(\.id).sorted()
    }

    private func method(_ body: String, params: String, members: String = "", imports: String = "") throws -> [String] {
        try findings("\(imports)class T {\n\(members)\n    int f(\(params)) {\n\(body)\n        return 0;\n    }\n}\n")
    }

    // MARK: Parameters

    func testANullableParameterMustBeCheckedBeforeItIsUsed() throws {
        XCTAssertEqual(try method("        p.length();", params: "@Nullable String p"), ["nullable-dereference"])
        XCTAssertEqual(try method("        if (p != null) { p.length(); }", params: "@Nullable String p"), [])
        XCTAssertEqual(try method("        if (p == null) { return 1; }\n        p.length();", params: "@Nullable String p"), [])
        XCTAssertEqual(try method("        p.length();", params: "@org.jetbrains.annotations.Nullable String p"), ["nullable-dereference"])
        XCTAssertEqual(try method("        p.length();", params: "@CheckForNull String p"), ["nullable-dereference"])
    }

    func testANonNullParameterIsNotReportedAndADefensiveCheckOfItIsNotRedundant() throws {
        XCTAssertEqual(try method("        p.length();", params: "@NonNull String p"), [])
        XCTAssertEqual(try method("        p.length();", params: "@NotNull String p"), [])
        XCTAssertEqual(try method("        if (p == null) { return 1; }\n        p.length();", params: "@NonNull String p"), [],
                       "the check is deliberate defence against a caller that breaks the promise")
        XCTAssertEqual(try method("        if (p != null) { p.length(); }", params: "@Nonnull String p"), [])
    }

    func testAnUnannotatedParameterStaysUnknown() throws {
        XCTAssertEqual(try method("        p.length();", params: "String p"), [])
        XCTAssertEqual(try method("        if (p == null) { return 1; }", params: "String p"), [])
    }

    func testContradictoryOrUnrelatedAnnotationsPromiseNothing() throws {
        XCTAssertEqual(try method("        p.length();", params: "@Nullable @NonNull String p"), [])
        XCTAssertEqual(try method("        p.length();", params: "@Deprecated String p"), [])
    }

    func testOnlyTheCheckOnAnAnnotatedParameterIsLeftAlone() throws {
        XCTAssertEqual(try method("        String s = \"a\";\n        if (s != null) { s.length(); }", params: "@NonNull String p"), ["redundant-null-check"],
                       "a local that is provably non-null is still reported")
    }

    func testAConstructorsParametersAreReadToo() throws {
        let source = "class T {\n    T(@Nullable String p) {\n        p.length();\n    }\n}\n"
        XCTAssertEqual(try findings(source), ["nullable-dereference"])
    }

    // MARK: Fields

    func testANullableFieldMustBeChecked() throws {
        XCTAssertEqual(try method("        label.length();", params: "", members: "    @Nullable String label;"), ["nullable-dereference"])
        XCTAssertEqual(try method("        if (label != null) { label.length(); }", params: "", members: "    @Nullable String label;"), [])
    }

    func testANullableFieldCheckDoesNotOutliveACallButIsNotReportedAfterIt() throws {
        let members = "    @Nullable String label;\n    void touch() {}"
        XCTAssertEqual(try method("        if (label != null) { touch(); label.length(); }", params: "", members: members), [],
                       "after a call it is unknown again, which is silent")
    }

    func testANonNullFieldSurvivesACall() throws {
        let members = "    @NonNull String label = \"a\";\n    void touch() {}"
        XCTAssertEqual(try method("        touch();\n        label.length();", params: "", members: members), [])
        XCTAssertEqual(try method("        label = null;\n        touch();\n        label.length();", params: "", members: members), [],
                       "after the call the promise holds again")
    }

    func testAnUnannotatedFieldIsUnknownFromTheStart() throws {
        XCTAssertEqual(try method("        label.length();", params: "", members: "    String label;"), [])
    }

    // MARK: Returns

    func testANullableReturnMustBeCheckedEvenWhenTheMethodCanBeOverridden() throws {
        let members = "    @Nullable String find() { return \"a\"; }"
        XCTAssertEqual(try method("        find().length();", params: "", members: members), ["nullable-dereference"])
        XCTAssertEqual(try method("        String s = find();\n        if (s != null) { s.length(); }", params: "", members: members), [])
    }

    func testANonNullReturnIsTrustedEvenWhenTheBodyReturnsSomethingUnknown() throws {
        let members = "    @NonNull String find(String key) { return key.trim(); }"
        XCTAssertEqual(try method("        find(\"k\").length();", params: "", members: members), [])
    }

    func testAnAnnotationOnOneOverloadDoesNotSpeakForTheOther() throws {
        let members = "    @Nullable String find(int a) { return null; }\n    String find(String a) { return a; }"
        XCTAssertEqual(try method("        find(1).length();", params: "", members: members), [],
                       "two methods of that name and arity: the call may reach either, so nothing is claimed")
        let different = "    @Nullable String find(int a) { return null; }\n    String find() { return \"\"; }"
        XCTAssertEqual(try method("        find(1).length();", params: "", members: different), ["nullable-dereference"])
    }

    // MARK: Contracts

    func testRequireNonNullMakesItsArgumentNonNull() throws {
        let imports = "import java.util.Objects;\n"
        XCTAssertEqual(try method("        Objects.requireNonNull(p);\n        p.length();", params: "@Nullable String p", imports: imports), [])
        XCTAssertEqual(try method("        String s = Objects.requireNonNull(p, \"p\");\n        s.length();", params: "@Nullable String p", imports: imports), [])
        XCTAssertEqual(try method("        p.length();", params: "@Nullable String p", imports: imports), ["nullable-dereference"], "without the call it still warns")
    }

    func testTheContractNeedsTheRealClassImported() throws {
        // A local that is nullable by flow (not by annotation) is not cleared by being handed to a call, so the import
        // is what decides whether `Objects.requireNonNull` is the well-known one.
        let local = "        String s = null;\n        if (n > 0) { s = \"a\"; }\n        Objects.requireNonNull(s);\n        s.length();"
        XCTAssertEqual(try method(local, params: "int n", imports: "import java.util.Objects;\n"), [])
        XCTAssertEqual(try method(local, params: "int n"), ["nullable-dereference"], "no import: it could be any class named Objects")
        XCTAssertEqual(try method(local, params: "int n", imports: "import java.util.*;\n"), [])
        XCTAssertEqual(try method(local, params: "int n", imports: "import other.Objects;\n"), ["nullable-dereference"])
    }

    func testGuavaAndCommonsChecksAreKnownToo() throws {
        XCTAssertEqual(try method("        Preconditions.checkNotNull(p);\n        p.length();", params: "@Nullable String p",
                                  imports: "import com.google.common.base.Preconditions;\n"), [])
        XCTAssertEqual(try method("        Validate.notNull(p);\n        p.length();", params: "@Nullable String p",
                                  imports: "import org.apache.commons.lang3.Validate;\n"), [])
    }

    // MARK: Staying quiet where a guard may be out of sight

    func testHandingANullableParameterToACallClearsItBecauseTheCalleeMayBeTheGuard() throws {
        XCTAssertEqual(try method("        if (!hasText(p)) { return 1; }\n        p.length();", params: "@Nullable String p"), [],
                       "hasText(p) may mean `null -> false`; its contract is in another class")
        XCTAssertEqual(try method("        check(p);\n        p.length();", params: "@Nullable String p"), [])
        XCTAssertEqual(try method("        p.length();", params: "@Nullable String p", members: "    void unrelated(String q) {}"), ["nullable-dereference"],
                       "a call that does not take the parameter changes nothing")
    }

    func testANullableFieldHandedToACallIsClearedToo() throws {
        XCTAssertEqual(try method("        if (isEmpty(label)) { return 1; }\n        label.length();", params: "", members: "    @Nullable String label;"), [])
    }

    func testTheSameCallAskedAgainAfterANullCheckIsNotReported() throws {
        let members = "    @Nullable String find() { return null; }"
        XCTAssertEqual(try method("        if (find() != null) { find().length(); }", params: "", members: members), [])
        XCTAssertEqual(try method("        if (find() != null) { return 1; }\n        find().length();", params: "", members: members), [],
                       "deliberately quiet: the check is seen anywhere in the body, not on this path")
        XCTAssertEqual(try method("        find().length();", params: "", members: members), ["nullable-dereference"])
    }

    func testAssertionHelpersNarrowWhatFollows() throws {
        let spring = "import org.springframework.util.Assert;\n"
        XCTAssertEqual(try method("        Assert.state(p != null, \"no p\");\n        p.length();", params: "@Nullable String p", imports: spring), [])
        XCTAssertEqual(try method("        Assert.isTrue(p != null, \"no p\");\n        p.length();", params: "@Nullable String p", imports: spring), [])
        XCTAssertEqual(try method("        Assert.state(n > 0, \"n\");\n        p.length();", params: "@Nullable String p, int n", imports: spring), ["nullable-dereference"],
                       "an assertion about something else says nothing about p")
        XCTAssertEqual(try method("        Preconditions.checkArgument(p != null);\n        p.length();", params: "@Nullable String p",
                                  imports: "import com.google.common.base.Preconditions;\n"), [])
        XCTAssertEqual(try method("        Assert.state(p != null, \"no p\");\n        p.length();", params: "@Nullable String p"), ["nullable-dereference"],
                       "no import: it could be any class named Assert")
    }

    func testAClassInTheSamePackageNeedsNoImport() throws {
        let source = "package org.springframework.util;\nclass T {\n    int f(@Nullable String p) {\n        Assert.state(p != null, \"no p\");\n        p.length();\n        return 0;\n    }\n}\n"
        XCTAssertEqual(try findings(source), [])
        let shadowed = "package org.springframework.util;\nclass Assert {}\nclass T {\n    int f(@Nullable String p) {\n        Assert.state(p != null, \"no p\");\n        p.length();\n        return 0;\n    }\n}\n"
        XCTAssertEqual(try findings(shadowed), ["nullable-dereference"], "the file declares its own Assert")
    }

    func testAnAnnotationOnAnArrayTypeIsNotAboutTheArray() throws {
        XCTAssertEqual(try method("        a.length();", params: "@Nullable String[] a"), [],
                       "JSpecify's `@Nullable String[]` means nullable elements; the other convention means a nullable array")
        XCTAssertEqual(try method("        a.length();", params: "@Nullable String a"), ["nullable-dereference"])
        let members = "    @Nullable String[] names() { return null; }"
        XCTAssertEqual(try method("        names().length;", params: "", members: members), [])
    }
}
