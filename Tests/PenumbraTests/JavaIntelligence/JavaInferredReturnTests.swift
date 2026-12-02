import XCTest
@testable import JavaIntelligence

/// A method nothing can override and whose own `return` statements show a null is recorded, when the index reads the source
/// file, as returning `@Nullable`; a call from another file then uses it like an annotation.
final class JavaInferredReturnTests: XCTestCase {
    private var scratch: URL!
    private let url = URL(fileURLWithPath: "/proj/T.java")

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("inferred-return-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private let utilSource = """
    package lib;
    import java.util.function.Supplier;
    public class Util {
        static String lookup(String s) { return s; }
        public static String maybe(int n) { if (n > 0) { return null; } return "a"; }
        public static String alwaysNull() { return null; }
        public String instance(int n) { if (n > 0) { return null; } return "a"; }
        public final String finalMethod(int n) { if (n > 0) { return null; } return "a"; }
        public static String unknownOnly(String s) { return s.trim(); }
        public static String ternary(int n) { return n > 0 ? null : "a"; }
        public static String nullIn(String s) { if (s == null) { return null; } return s.trim(); }
        public static String nullInTernary(String s) { return s == null ? null : s.trim(); }
        public static String nullInTernaryFlipped(String s) { return s != null ? s.trim() : null; }
        public static String tail(String s) { if (s != null) { return s.trim(); } return null; }
        public static String alternative(String s) { if (s != null) { return s.trim(); } else { return null; } }
        public static String nullInOr(String s) { if (s == null || s.isEmpty()) { return null; } return s.trim(); }
        public static String local(String s) { String r = lookup(s); if (r == null) { return null; } return r; }
        public static String otherCondition(String s, int n) { if (n < 0) { return null; } return s; }
        public static String boundary(String p) { String sp = p; if (sp == null) { return null; } return p; }
        @NonNull public static String annotated() { return null; }
        @Nullable public String annotatedNullable() { return "a"; }
        public static int primitive() { return 0; }
        public static void nothing() { }
        public static Supplier<String> supplier() { return () -> null; }
        public static Object inner() { Object o = new Object() { Object x() { return null; } }; return o; }
        private static String hidden(int n) { return n > 0 ? null : "a"; }
        public abstract static class Base { public abstract String abs(); public String open() { return null; } }
        public interface Api { static String make() { return null; } default String dflt() { return null; } String declared(); }
    }
    final class Sealed { public String inst(int n) { if (n > 0) { return null; } return "a"; } }
    record Rec(int a) { String m() { return null; } }
    """

    private func inferred(_ source: String, name: String, in className: String = "Util") -> JavaDeclaredNullness?? {
        let stubs = JavaSourceStubBuilder.build(source: source, url: URL(fileURLWithPath: "/lib/Util.java"), inferringReturns: true).classes
        guard let method = stubs.first(where: { $0.simpleName == className })?.methods.first(where: { $0.name == name }) else { return .none }
        return .some(method.returnNullness)
    }

    private func result(_ name: String, in className: String = "Util") throws -> JavaDeclaredNullness? {
        let value = try XCTUnwrap(inferred(utilSource, name: name, in: className), "no method \(name)")
        return value
    }

    // MARK: Which methods, and which returns

    func testAMethodNothingCanOverrideThatReturnsNullOnSomePathIsNullable() throws {
        for name in ["maybe", "alwaysNull", "ternary", "local", "otherCondition", "boundary"] {
            XCTAssertEqual(try result(name), .nullable, name)
        }
        XCTAssertEqual(try result("finalMethod"), .nullable)
        XCTAssertEqual(try result("inst", in: "Sealed"), .nullable, "a final class")
        XCTAssertEqual(try result("m", in: "Rec"), .nullable, "a record")
        XCTAssertEqual(try result("make", in: "Api"), .nullable, "a static interface method")
    }

    func testAMethodThatCouldBeOverriddenIsNotJudgedFromItsBody() throws {
        XCTAssertNil(try result("instance"))
        XCTAssertNil(try result("open", in: "Base"))
        XCTAssertNil(try result("dflt", in: "Api"))
        XCTAssertNil(try result("declared", in: "Api"))
        XCTAssertNil(try result("abs", in: "Base"))
        XCTAssertNil(try result("hidden"), "private: nothing outside the file calls it")
    }

    func testNullInNullOutIsNotAReturnOfNull() throws {
        for name in ["nullIn", "nullInTernary", "nullInTernaryFlipped", "tail", "alternative", "nullInOr"] {
            XCTAssertNil(try result(name), name)
        }
    }

    func testAParameterNameInsideAnotherNameIsNotACheck() throws {
        // `sp == null` contains `p == null`, but `sp` is a local, so the null it returns is a real one.
        XCTAssertEqual(try result("boundary"), .nullable)
    }

    func testOtherBodiesAndTypesAreNotReadAsReturns() throws {
        XCTAssertNil(try result("unknownOnly"))
        XCTAssertNil(try result("primitive"))
        XCTAssertNil(try result("nothing"))
        XCTAssertNil(try result("supplier"), "a lambda's own return is not the method's")
        XCTAssertNil(try result("inner"), "nor an anonymous class's")
    }

    func testAnAnnotationWinsOverTheBody() throws {
        XCTAssertEqual(try result("annotated"), .nonNull)
        XCTAssertEqual(try result("annotatedNullable"), .nullable)
    }

    func testStubsAreBuiltWithoutReadingBodiesUnlessAsked() throws {
        let stubs = JavaSourceStubBuilder.build(source: utilSource, url: URL(fileURLWithPath: "/lib/Util.java")).classes
        let util = try XCTUnwrap(stubs.first { $0.simpleName == "Util" })
        XCTAssertNil(util.methods.first { $0.name == "maybe" }?.returnNullness, "the default build never reads a body")
        XCTAssertEqual(util.methods.first { $0.name == "annotatedNullable" }?.returnNullness, .nullable, "an annotation is still read")
    }

    func testTheInferredResultSurvivesTheShardAndListsItsName() throws {
        let stubs = JavaSourceStubBuilder.build(source: utilSource, url: URL(fileURLWithPath: "/lib/Util.java"), inferringReturns: true).classes
        let shard = scratch.appendingPathComponent("util.idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let reader = try JavaIndexShardReader(url: shard)
        let util = try XCTUnwrap(reader.classStub(named: "lib.Util"))
        XCTAssertEqual(util.methods.first { $0.name == "maybe" }?.returnNullness, .nullable)
        XCTAssertTrue(reader.nullnessNames.nullableMethods.isSuperset(of: ["maybe", "alwaysNull", "ternary", "finalMethod", "make", "annotatedNullable"]))
        XCTAssertFalse(reader.nullnessNames.nullableMethods.contains("nullIn"))
    }

    // MARK: Across files

    private func index(inferring: Bool = true) async throws -> JavaIndex {
        let objectLib = "package java.lang;\npublic class Object { }\npublic class String { public int length() { return 0; } public String trim() { return this; } public boolean isEmpty() { return true; } }"
        var stubs: [JavaClassStub] = []
        for (number, text) in [objectLib, utilSource].enumerated() {
            stubs += JavaSourceStubBuilder.build(source: text, url: scratch.appendingPathComponent("Lib\(number).java"), inferringReturns: inferring).classes
        }
        let shard = scratch.appendingPathComponent("\(UUID().uuidString).idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard))])
        return index
    }

    private func findings(_ statements: String, index: JavaIndex) async throws -> [String] {
        let source = "import lib.Util;\nclass T {\n    int f(Util u, String k, int n) {\n\(statements)\n        return 0;\n    }\n}\n"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: index))
        await JavaCallNullness.prepare(context: context)
        return JavaInspectionRunner.runFlow(context: context, enabled: [.nullDereference, .nullableDereference, .redundantNullCheck]).map(\.id).sorted()
    }

    func testACallToAMethodOfAnotherFileThatReturnsNullIsReported() async throws {
        let index = try await index()
        let direct = try await findings("        Util.maybe(n).length();", index: index)
        XCTAssertEqual(direct, ["nullable-dereference"])
        let stored = try await findings("        String s = Util.ternary(n);\n        s.length();", index: index)
        XCTAssertEqual(stored, ["nullable-dereference"])
        let viaFinal = try await findings("        u.finalMethod(n).length();", index: index)
        XCTAssertEqual(viaFinal, ["nullable-dereference"])
    }

    func testNothingIsReportedForWhatTheBodyDoesNotShow() async throws {
        let index = try await index()
        for call in ["u.instance(n)", "Util.nullIn(k)", "Util.tail(k)", "Util.nullInTernary(k)", "Util.unknownOnly(k)", "Util.annotated()"] {
            let found = try await findings("        \(call).length();", index: index)
            XCTAssertEqual(found, [], call)
        }
    }

    func testAGuardedCallIsNotReported() async throws {
        let index = try await index()
        let checked = try await findings("        String s = Util.maybe(n);\n        if (s != null) { s.length(); }", index: index)
        XCTAssertEqual(checked, [])
        let sameCall = try await findings("        if (Util.maybe(n) != null) { Util.maybe(n).length(); }", index: index)
        XCTAssertEqual(sameCall, [])
    }

    func testAnIndexBuiltWithoutInferenceSeesNothing() async throws {
        let index = try await index(inferring: false)
        let found = try await findings("        Util.maybe(n).length();", index: index)
        XCTAssertEqual(found, [])
    }

    // MARK: Package-private methods: the family is the package

    private let packageSource = """
    package lib;
    public class Pkg {
        String pending(int n) { if (n > 0) { return null; } return "a"; }
        String overriddenSame(int n) { return n > 0 ? null : "a"; }
        String overriddenGrand(int n) { return n > 0 ? null : "a"; }
        String otherArity(int n) { return n > 0 ? null : "a"; }
        String nullIn(String s) { if (s == null) { return null; } return s; }
        public String publicOne(int n) { return n > 0 ? null : "a"; }
        protected String protectedOne(int n) { return n > 0 ? null : "a"; }
        private String privateOne(int n) { return n > 0 ? null : "a"; }
        static String staticOne(int n) { return n > 0 ? null : "a"; }
        final String finalOne(int n) { return n > 0 ? null : "a"; }
        String fine(int n) { return "a"; }
    }
    class Sub extends Pkg { @Override String overriddenSame(int n) { return "x"; } }
    class Grand extends Sub {
        @Override String overriddenGrand(int n) { return "y"; }
        String otherArity(int n, int m) { return null; }
    }
    enum Mode { A; String pending(int n) { return n > 0 ? null : "a"; } }
    """

    private let farSource = "package other;\nimport lib.Pkg;\npublic class Far extends Pkg { String pending(int n) { return \"far\"; } }"

    private func pendingMark(_ name: String) throws -> JavaDeclaredNullness? {
        let stubs = JavaSourceStubBuilder.build(source: packageSource, url: URL(fileURLWithPath: "/lib/Pkg.java"), inferringReturns: true).classes
        let pkg = try XCTUnwrap(stubs.first { $0.simpleName == "Pkg" })
        return try XCTUnwrap(pkg.methods.first { $0.name == name }, name).returnNullness
    }

    func testAPackagePrivateInstanceMethodIsMarkedPendingTheFamilyCheck() throws {
        for name in ["pending", "overriddenSame", "overriddenGrand", "otherArity"] {
            XCTAssertEqual(try pendingMark(name), .nullableIfNotOverridden, name)
        }
        XCTAssertEqual(try pendingMark("staticOne"), .nullable, "nothing can override it: no check needed")
        XCTAssertEqual(try pendingMark("finalOne"), .nullable)
        for name in ["nullIn", "publicOne", "protectedOne", "privateOne", "fine"] {
            XCTAssertNil(try pendingMark(name), name)
        }
    }

    func testAnEnumsMethodIsNotMarkedBecauseItsConstantsMayOverrideIt() throws {
        let stubs = JavaSourceStubBuilder.build(source: packageSource, url: URL(fileURLWithPath: "/lib/Pkg.java"), inferringReturns: true).classes
        let mode = try XCTUnwrap(stubs.first { $0.simpleName == "Mode" })
        XCTAssertNil(mode.methods.first { $0.name == "pending" }?.returnNullness)
    }

    private func packageIndex(extra: [String] = []) async throws -> JavaIndex {
        let objectLib = "package java.lang;\npublic class Object { }\npublic class String { public int length() { return 0; } }"
        var stubs: [JavaClassStub] = []
        for (number, text) in ([objectLib, packageSource] + extra).enumerated() {
            let file = scratch.appendingPathComponent("P\(number).java")
            try text.write(to: file, atomically: true, encoding: .utf8)   // the anonymous-class scan reads the package's files
            stubs += JavaSourceStubBuilder.build(source: text, url: file, inferringReturns: true).classes
        }
        let shard = scratch.appendingPathComponent("\(UUID().uuidString).idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard))])
        return index
    }

    private func packageFindings(_ call: String, index: JavaIndex, type: String = "Pkg", members: String = "") async throws -> [String] {
        let source = "package lib;\nclass Caller {\n\(members)    int f(\(type) p, int n) {\n        \(call).length();\n        return 0;\n    }\n}\n"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: URL(fileURLWithPath: "/lib/Caller.java"), index: index))
        await JavaCallNullness.prepare(context: context)
        return JavaInspectionRunner.runFlow(context: context, enabled: [.nullableDereference, .nullDereference]).map(\.id).sorted()
    }

    func testAMethodNoClassOfThePackageOverridesIsReported() async throws {
        let index = try await packageIndex()
        let direct = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(direct, ["nullable-dereference"])
        let throughSubclass = try await packageFindings("p.pending(n)", index: index, type: "Grand")
        XCTAssertEqual(throughSubclass, ["nullable-dereference"], "inherited, not overridden, by Sub and Grand")
        let otherArity = try await packageFindings("p.otherArity(n)", index: index)
        XCTAssertEqual(otherArity, ["nullable-dereference"], "Grand's otherArity takes two arguments")
    }

    func testAnOverrideInThePackageEndsTheClaim() async throws {
        let index = try await packageIndex()
        let direct = try await packageFindings("p.overriddenSame(n)", index: index)
        XCTAssertEqual(direct, [])
        let transitive = try await packageFindings("p.overriddenGrand(n)", index: index)
        XCTAssertEqual(transitive, [], "Grand is two levels below Pkg")
    }

    func testAMethodOfTheSameNameInAnotherPackageIsNotAnOverride() async throws {
        let index = try await packageIndex(extra: [farSource])
        let found = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(found, ["nullable-dereference"], "a package-private method is not inherited outside its package")
    }

    func testAnOpenBufferThatOverridesEndsTheClaim() async throws {
        let index = try await packageIndex()
        let before = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(before, ["nullable-dereference"])
        let buffer = JavaSourceStubBuilder.build(
            source: "package lib;\nclass Live extends Pkg { @Override String pending(int n) { return \"live\"; } }",
            url: URL(fileURLWithPath: "/lib/Live.java"), inferringReturns: true).classes
        await index.replaceOverlay(removing: [], adding: buffer)
        let after = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(after, [], "an unsaved class of the package overrides it")
        await index.replaceOverlay(removing: ["lib.Live"], adding: [])
        let closed = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(closed, ["nullable-dereference"])
    }

    // MARK: Anonymous and local classes of the package

    private func holder(_ lines: [String], package: String = "lib") -> String {
        (["package \(package);", "import lib.Pkg;", "class Holder\(package.count) {"] + lines + ["}"]).joined(separator: "\n")
    }

    func testAnAnonymousClassOfAnotherFileThatOverridesEndsTheClaim() async throws {
        let index = try await packageIndex(extra: [holder(["    Pkg make() { return new Pkg() { @Override String pending(int n) { return \"x\"; } }; }"])])
        let found = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(found, [], "an anonymous Pkg in the same package overrides pending")
        let other = try await packageFindings("p.otherArity(n)", index: index)
        XCTAssertEqual(other, ["nullable-dereference"], "it overrides pending only")
    }

    func testAnAnonymousSubclassOfASubtypeEndsTheClaim() async throws {
        let index = try await packageIndex(extra: [holder(["    Sub make() { return new Sub() { String pending(int n) { return \"x\"; } }; }"])])
        let found = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(found, [])
    }

    func testALocalClassThatOverridesEndsTheClaim() async throws {
        let index = try await packageIndex(extra: [holder(["    Pkg make() { class Local extends Pkg { @Override String pending(int n) { return \"x\"; } } return new Local(); }"])])
        let found = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(found, [])
    }

    func testAnAnonymousClassInTheBufferBeingAnalysedEndsTheClaim() async throws {
        let index = try await packageIndex()
        // Not on disk: it is in the text under analysis.
        let found = try await packageFindings(
            "p.pending(n)", index: index,
            members: "    Pkg make() { return new Pkg() { @Override String pending(int n) { return \"x\"; } }; }\n")
        XCTAssertEqual(found, [])
    }

    func testAnAnonymousClassThatDoesNotOverrideIsIgnored() async throws {
        let index = try await packageIndex(extra: [holder([
            "    Pkg a() { return new Pkg() { String unrelated(int n) { return \"x\"; } }; }",
            "    Pkg b() { return new Pkg() { String pending(int n, int m) { return \"x\"; } }; }",
            "    Object c() { return new Object() { String pending(int n) { return \"x\"; } }; }",
        ])])
        let found = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(found, ["nullable-dereference"], "another method, another arity, another type")
    }

    func testAnAnonymousClassOfAnotherPackageCannotOverrideIt() async throws {
        let index = try await packageIndex(extra: [holder(["    Pkg make() { return new Pkg() { String pending(int n) { return \"x\"; } }; }"], package: "other")])
        let found = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(found, ["nullable-dereference"], "a package-private method is not inherited outside its package")
    }

    func testAFileThatCannotBeReadMeansItMayOverride() async throws {
        let index = try await packageIndex()
        try FileManager.default.removeItem(at: scratch.appendingPathComponent("P1.java"))
        let found = try await packageFindings("p.pending(n)", index: index)
        XCTAssertEqual(found, [], "the package's source is not there to be checked, so nothing is claimed")
    }

    func testTheOtherAccessLevelsAreNeverClaimedFromTheirBodies() async throws {
        let index = try await packageIndex()
        for call in ["p.publicOne(n)", "p.protectedOne(n)", "p.nullIn(\"x\")", "p.fine(n)"] {
            let found = try await packageFindings(call, index: index)
            XCTAssertEqual(found, [], call)
        }
    }

    func testThePendingMarkNeverCountsAsNullableUntilChecked() throws {
        // Names are listed so the call is resolved; the stub itself says nothing a consumer could take for a promise.
        let stubs = JavaSourceStubBuilder.build(source: packageSource, url: URL(fileURLWithPath: "/lib/Pkg.java"), inferringReturns: true).classes
        var names = JavaNullnessNames()
        stubs.forEach { names.add($0) }
        XCTAssertTrue(names.nullableMethods.contains("pending"))
        XCTAssertFalse(names.nullableMethods.contains("fine"))
        XCTAssertNotEqual(try pendingMark("pending"), .nullable)
    }

    // MARK: An open buffer

    func testTheOverlayVersionMovesWhenWhatABodyShowsFlips() async throws {
        let index = JavaIndex()
        func stubs(_ body: String, annotation: String = "") -> [JavaClassStub] {
            JavaSourceStubBuilder.build(
                source: "package lib;\npublic class Live {\n    \(annotation) public static String f(int n) { \(body) }\n}",
                url: URL(fileURLWithPath: "/lib/Live.java"), inferringReturns: true).classes
        }
        await index.replaceOverlay(removing: [], adding: stubs("return \"a\";"))
        let start = await index.overlayDeclarationsVersion
        await index.replaceOverlay(removing: [], adding: stubs("return \"b\";"))
        let sameShape = await index.overlayDeclarationsVersion
        XCTAssertEqual(sameShape, start, "a body edit that changes nothing another file can see")
        await index.replaceOverlay(removing: [], adding: stubs("if (n > 0) { return null; } return \"a\";"))
        let flipped = await index.overlayDeclarationsVersion
        XCTAssertGreaterThan(flipped, sameShape, "the method now returns null on some path")
        await index.replaceOverlay(removing: [], adding: stubs("if (n > 0) { return null; } return \"b\";"))
        let stillNull = await index.overlayDeclarationsVersion
        XCTAssertEqual(stillNull, flipped)
        await index.replaceOverlay(removing: [], adding: stubs("return \"a\";", annotation: "@NonNull"))
        let annotated = await index.overlayDeclarationsVersion
        XCTAssertGreaterThan(annotated, stillNull, "an annotation changes what another file reads too")
        let names = await index.nullnessNames()
        XCTAssertFalse(names.buffers.nullableMethods.contains("f"))
    }
}
