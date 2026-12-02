import XCTest
@testable import JavaIntelligence

/// The flow analysis reads what the annotations on a field of another class promise: the stub records it,
/// `JavaFieldNullness.prepare` resolves the reads that matter before the interpreter runs.
final class JavaFieldNullnessTests: XCTestCase {
    private var scratch: URL!
    private let url = URL(fileURLWithPath: "/proj/T.java")
    private let rules: Set<JavaInspectionRule> = [.nullDereference, .nullableDereference, .redundantNullCheck]

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("field-nullness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private let objectLib = "package java.lang;\npublic class Object { public String toString() { return null; } }\npublic class String { public int length() { return 0; } public String trim() { return this; } }"

    private let holderLib = """
    package lib;
    public class Holder {
        public @Nullable String name;
        public String plain;
        public @NonNull String must = "";
        public static @Nullable String SHARED;
        public Holder next;
    }
    """

    private let baseLib = """
    package lib;
    public class Base {
        protected @Nullable String inherited;
        protected String ordinary;
    }
    """

    private func index(sources: [String], stubs extra: [JavaClassStub] = []) async throws -> JavaIndex {
        var stubs = extra
        for (number, text) in sources.enumerated() {
            let file = scratch.appendingPathComponent("Lib\(number).java")
            try text.write(to: file, atomically: true, encoding: .utf8)
            stubs += JavaSourceStubBuilder.build(source: text, url: file).classes
        }
        let shard = scratch.appendingPathComponent("\(UUID().uuidString).idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard))])
        return index
    }

    private func findings(_ source: String, index: JavaIndex) async throws -> [String] {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: index))
        await JavaCallNullness.prepare(context: context)
        await JavaFieldNullness.prepare(context: context)
        return JavaInspectionRunner.runFlow(context: context, enabled: rules).map(\.id).sorted()
    }

    private func body(_ statements: String, params: String = "Holder h, String k") -> String {
        "import lib.Holder;\nclass T {\n    int f(\(params)) {\n\(statements)\n        return 0;\n    }\n    void check(String s) { }\n}\n"
    }

    private func subclass(_ statements: String, members: String = "") -> String {
        "import lib.Base;\nclass T extends Base {\n\(members)    int f(String k) {\n\(statements)\n        return 0;\n    }\n}\n"
    }

    // MARK: Fields of other classes

    func testADereferencedNullableFieldOfAnotherClassIsReported() async throws {
        let index = try await index(sources: [objectLib, holderLib])
        let found = try await findings(body("        h.name.length();"), index: index)
        XCTAssertEqual(found, ["nullable-dereference"])
        let viaStatic = try await findings(body("        Holder.SHARED.length();"), index: index)
        XCTAssertEqual(viaStatic, ["nullable-dereference"])
        let chained = try await findings(body("        h.next.name.length();"), index: index)
        XCTAssertEqual(chained, ["nullable-dereference"])
    }

    func testAnUnannotatedOrNonNullFieldIsNotReported() async throws {
        let index = try await index(sources: [objectLib, holderLib])
        let plain = try await findings(body("        h.plain.length();"), index: index)
        XCTAssertEqual(plain, [])
        let nonNull = try await findings(body("        h.must.length();"), index: index)
        XCTAssertEqual(nonNull, [])
        let defensive = try await findings(body("        if (h.must == null) { return 1; }"), index: index)
        XCTAssertEqual(defensive, [], "a defensive check against a @NonNull field is not redundant: only @Nullable is read")
    }

    func testEveryGuardTheAnalysisDoesNotFollowSilencesTheSameAccess() async throws {
        let index = try await index(sources: [objectLib, holderLib])
        let cases = [
            "        if (h.name != null) { h.name.length(); }",
            "        if (h.name == null) { return 1; }\n        h.name.length();",
            "        h.name = k;\n        h.name.length();",
            "        check(h.name);\n        h.name.length();",
            "        if (h.name instanceof String) { h.name.length(); }",
            "        if (h.name != null) { String n = h.name; n.length(); }",
            "        h.name = null;",
        ]
        for statements in cases {
            let found = try await findings(body(statements), index: index)
            XCTAssertEqual(found, [], statements)
        }
    }

    func testAnUnrelatedAccessOfTheSameNameStillReports() async throws {
        // The guard is the text `h.name`; another receiver's `name` is a different question.
        let index = try await index(sources: [objectLib, holderLib])
        let found = try await findings(body("        if (h.name != null) { h.next.name.length(); }"), index: index)
        XCTAssertEqual(found, ["nullable-dereference"])
    }

    func testANullableFieldCopiedToAVariableMustBeCheckedBeforeUse() async throws {
        let index = try await index(sources: [objectLib, holderLib])
        let unchecked = try await findings(body("        String n = h.name;\n        n.length();"), index: index)
        XCTAssertEqual(unchecked, ["nullable-dereference"])
        let checked = try await findings(body("        String n = h.name;\n        if (n != null) { n.length(); }"), index: index)
        XCTAssertEqual(checked, [])
        let handedOn = try await findings(body("        String n = h.name;\n        check(n);\n        n.length();"), index: index)
        XCTAssertEqual(handedOn, [], "the callee may be the guard")
    }

    func testAReceiverThatCannotBeTypedIsNotReported() async throws {
        let index = try await index(sources: [objectLib, holderLib])
        let found = try await findings(body("        unknown().name.length();\n        mystery.name.length();"), index: index)
        XCTAssertEqual(found, [])
    }

    // MARK: Inherited fields

    func testABareNameInheritedFromAnotherFileIsReported() async throws {
        let index = try await index(sources: [objectLib, baseLib])
        let found = try await findings(subclass("        inherited.length();"), index: index)
        XCTAssertEqual(found, ["nullable-dereference"])
        let viaThis = try await findings(subclass("        this.inherited.length();"), index: index)
        XCTAssertEqual(viaThis, ["nullable-dereference"])
        let ordinary = try await findings(subclass("        ordinary.length();"), index: index)
        XCTAssertEqual(ordinary, [])
    }

    func testALocalOrADeclaredFieldHidesTheInheritedOne() async throws {
        let index = try await index(sources: [objectLib, baseLib])
        let local = try await findings(subclass("        String inherited = k;\n        inherited.length();"), index: index)
        XCTAssertEqual(local, [])
        let parameter = try await findings(subclass("        k.length();", members: "    int g(String inherited) { return inherited.length(); }\n"), index: index)
        XCTAssertEqual(parameter, [])
        let hiding = try await findings(subclass("        inherited.length();", members: "    String inherited = \"\";\n"), index: index)
        XCTAssertEqual(hiding, [], "the class's own, unannotated field wins")
    }

    func testAnInheritedFieldIsReportedUnlessTheBodyGuardsIt() async throws {
        let index = try await index(sources: [objectLib, baseLib])
        for statements in ["        if (inherited != null) { inherited.length(); }", "        if (inherited == null) { return 1; }\n        inherited.length();", "        inherited = k;\n        inherited.length();"] {
            let found = try await findings(subclass(statements), index: index)
            XCTAssertEqual(found, [], statements)
        }
    }

    // MARK: Opening an unsaved buffer, and the cost

    func testAnOpenBufferDeclaringANullableFieldIsSeenByAnotherFile() async throws {
        let index = try await index(sources: [objectLib])
        let text = "package lib;\npublic class Live {\n    public @Nullable String fromBuffer;\n}"
        let file = scratch.appendingPathComponent("Live.java")
        try text.write(to: file, atomically: true, encoding: .utf8)
        await index.replaceOverlay(removing: [], adding: JavaSourceStubBuilder.build(source: text, url: file).classes)
        let found = try await findings("import lib.Live;\nclass T {\n    int f(Live live) {\n        live.fromBuffer.length();\n        return 0;\n    }\n}\n", index: index)
        XCTAssertEqual(found, ["nullable-dereference"])
    }

    func testAnIndexWithNoNullableFieldsResolvesNothing() async throws {
        let index = try await index(sources: [objectLib, "package lib;\npublic class Holder { public String name; }"])
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(body("        h.name.length();")))
        let context = try XCTUnwrap(JavaInspectionContext(source: body("        h.name.length();"), tree: tree, url: url, index: index))
        await JavaFieldNullness.prepare(context: context)
        XCTAssertEqual(tree.declarationCache.calleeVerdictCount, 0)
    }

    // MARK: A dependency (class files)

    func testCompiledFieldsOfADependencyAreRead() async throws {
        let holder = try await JavaAnnotatedLibraryFixture.compile("p.Holder", in: scratch)
        let index = try await index(sources: [objectLib], stubs: [holder])
        let source = "import p.Holder;\nclass T {\n    int f(Holder h) {\n        h.%@.length();\n        return 0;\n    }\n}\n"
        for field in ["jspecifyField", "jetbrainsField", "checkField", "arrayField"] {
            let found = try await findings(String(format: source, field), index: index)
            XCTAssertEqual(found, ["nullable-dereference"], field)
        }
        for field in ["notNullField", "elementsField", "plainField"] {
            let found = try await findings(String(format: source, field), index: index)
            XCTAssertEqual(found, [], field)
        }
    }
}
