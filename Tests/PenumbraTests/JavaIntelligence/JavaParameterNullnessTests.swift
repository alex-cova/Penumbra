import XCTest
@testable import JavaIntelligence

/// A call that passes `null`, or a value that is null on some path, to a parameter annotated `@NonNull`: the parameter's
/// promise comes from this file's own declaration, from another file's stub or from a dependency's class file
/// (`JavaParameterNullness.prepare` resolves those before the interpreter runs).
final class JavaParameterNullnessTests: XCTestCase {
    private var scratch: URL!
    private let url = URL(fileURLWithPath: "/proj/T.java")
    private let rules: Set<JavaInspectionRule> = [.nullArgument, .nullableArgument]

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("param-nullness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private let objectLib = "package java.lang;\npublic class Object { public String toString() { return null; } }\npublic class String { public int length() { return 0; } }\npublic class Integer { }"

    private let serviceLib = """
    package lib;
    public class Service {
        public Service(@NonNull String name) {}
        public Service(String name, int size) {}
        public void save(@NonNull String key, String value) {}
        public void over(@NonNull String a) {}
        public void over(String a, String b) {}
        public static void load(@NotNull Object o) {}
        public void both(@NonNull String a) {}
        public void both(Integer a) {}
        public void plain(String a) {}
        public void many(@NonNull String a, @NonNull String b) {}
    }
    """

    private let holderLib = "package lib;\npublic class Holder {\n    public @Nullable String name;\n    public @Nullable String find(String k) { return null; }\n}"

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

    private func findings(_ source: String, index: JavaIndex, enabled: Set<JavaInspectionRule>? = nil) async throws -> [String] {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: index))
        await JavaCallNullness.prepare(context: context)
        await JavaFieldNullness.prepare(context: context)
        await JavaParameterNullness.prepare(context: context)
        return JavaInspectionRunner.runFlow(context: context, enabled: enabled ?? rules).map(\.id).sorted()
    }

    private func body(_ statements: String, members: String = "") -> String {
        "import lib.Service;\nimport lib.Holder;\nclass T {\n\(members)    int f(Service svc, Holder h, String k, boolean c) {\n\(statements)\n        return 0;\n    }\n}\n"
    }

    // MARK: Another file's methods and constructors

    func testANullLiteralForANonNullParameterIsReported() async throws {
        let index = try await index(sources: [objectLib, serviceLib])
        let first = try await findings(body("        svc.save(null, k);"), index: index)
        XCTAssertEqual(first, ["null-argument"])
        let second = try await findings(body("        svc.save(k, null);"), index: index)
        XCTAssertEqual(second, [], "the second parameter says nothing")
        let both = try await findings(body("        svc.many(null, null);"), index: index)
        XCTAssertEqual(both, ["null-argument", "null-argument"])
        let plain = try await findings(body("        svc.plain(null);"), index: index)
        XCTAssertEqual(plain, [])
    }

    func testAStaticMethodAndAConstructorAreChecked() async throws {
        let index = try await index(sources: [objectLib, serviceLib])
        let staticCall = try await findings(body("        Service.load(null);"), index: index)
        XCTAssertEqual(staticCall, ["null-argument"])
        let creation = try await findings(body("        new Service(null);"), index: index)
        XCTAssertEqual(creation, ["null-argument"])
        let otherConstructor = try await findings(body("        new Service(null, 3);"), index: index)
        XCTAssertEqual(otherConstructor, [], "the two-argument constructor promises nothing")
    }

    func testOverloadsMustAgreeAtTheIndex() async throws {
        let index = try await index(sources: [objectLib, serviceLib])
        let narrowed = try await findings(body("        svc.over(null);"), index: index)
        XCTAssertEqual(narrowed, ["null-argument"], "only the one-argument overload fits")
        let ambiguous = try await findings(body("        svc.both(null);"), index: index)
        XCTAssertEqual(ambiguous, [], "one overload promises nothing: a null may be meant for it")
    }

    func testAValueThatIsNullOnSomePathIsReportedWeaker() async throws {
        let index = try await index(sources: [objectLib, serviceLib])
        let maybe = try await findings(body("        String s = \"x\";\n        if (c) { s = null; }\n        svc.save(s, k);"), index: index)
        XCTAssertEqual(maybe, ["nullable-argument"])
        let checked = try await findings(body("        String s = \"x\";\n        if (c) { s = null; }\n        if (s != null) { svc.save(s, k); }"), index: index)
        XCTAssertEqual(checked, [])
        let certain = try await findings(body("        String s = null;\n        svc.save(s, k);"), index: index)
        XCTAssertEqual(certain, ["null-argument"])
        let unknown = try await findings(body("        svc.save(k, k);"), index: index)
        XCTAssertEqual(unknown, [], "a parameter of unknown nullness is not judged")
    }

    func testAConditionalWithANullArmIsReportedWhenPassed() async throws {
        let index = try await index(sources: [objectLib, serviceLib])
        let direct = try await findings(body("        svc.save(c ? null : k, k);"), index: index)
        XCTAssertEqual(direct, ["nullable-argument"])
        let stored = try await findings(body("        String s = c ? null : k;\n        svc.save(s, k);"), index: index)
        XCTAssertEqual(stored, ["nullable-argument"])
        let certain = try await findings(body("        svc.save(c ? null : null, k);"), index: index)
        XCTAssertEqual(certain, ["null-argument"])
        let fine = try await findings(body("        svc.save(c ? \"a\" : k, k);"), index: index)
        XCTAssertEqual(fine, [])
    }

    func testANullableResultOrFieldOfAnotherClassIsReportedWhenPassedOn() async throws {
        let index = try await index(sources: [objectLib, serviceLib, holderLib])
        let result = try await findings(body("        svc.save(h.find(k), k);"), index: index, enabled: rules.union([.nullableDereference]))
        XCTAssertEqual(result, ["nullable-argument"])
        let field = try await findings(body("        svc.save(h.name, k);"), index: index)
        XCTAssertEqual(field, ["nullable-argument"])
        let guardedField = try await findings(body("        if (h.name != null) { svc.save(h.name, k); }"), index: index)
        XCTAssertEqual(guardedField, [])
        let guardedCall = try await findings(body("        if (h.find(k) != null) { svc.save(h.find(k), k); }"), index: index)
        XCTAssertEqual(guardedCall, [])
    }

    func testADeliberateNullInATestIsNotReported() async throws {
        let index = try await index(sources: [objectLib, serviceLib])
        let lambda = try await findings(body("        assertThrows(NullPointerException.class, () -> svc.save(null, k));"), index: index)
        XCTAssertEqual(lambda, [])
        let caught = try await findings(body("        try {\n            svc.save(null, k);\n        } catch (NullPointerException e) {\n        }"), index: index)
        XCTAssertEqual(caught, [])
        let caughtOther = try await findings(body("        try {\n            svc.save(null, k);\n        } catch (java.io.IOException e) {\n        }"), index: index)
        XCTAssertEqual(caughtOther, ["null-argument"], "a catch of something else does not expect it")
        let inCatchBlock = try await findings(body("        try {\n            k.length();\n        } catch (NullPointerException e) {\n            svc.save(null, k);\n        }"), index: index)
        XCTAssertEqual(inCatchBlock, ["null-argument"], "only the try's own body is exempt")
    }

    func testNothingIsResolvedWhenNoStubPromisesANonNullParameter() async throws {
        let index = try await index(sources: [objectLib, "package lib;\npublic class Service { public void save(String key, String value) {} }"])
        let source = body("        svc.save(null, k);")
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: index))
        await JavaParameterNullness.prepare(context: context)
        XCTAssertNil(tree.declarationCache.nonNullParameters(forCallAt: 0))
        let found = try await findings(source, index: index)
        XCTAssertEqual(found, [])
    }

    func testTheRulesAreOffWhenNeitherIsEnabled() async throws {
        let index = try await index(sources: [objectLib, serviceLib])
        let found = try await findings(body("        svc.save(null, k);"), index: index, enabled: [.nullDereference])
        XCTAssertEqual(found, [])
    }

    // MARK: This file's own methods and constructors

    func testAMethodOrConstructorOfTheSameFileIsChecked() async throws {
        let index = try await index(sources: [objectLib])
        let members = """
            T() {}
            T(@NonNull String name) {}
            void take(@NonNull String x, String y) {}
            static void make(@NotNull String x) {}

        """
        let call = try await findings(body("        take(null, k);\n        this.take(null, k);", members: members), index: index)
        XCTAssertEqual(call, ["null-argument", "null-argument"])
        let staticCall = try await findings(body("        make(null);", members: members), index: index)
        XCTAssertEqual(staticCall, ["null-argument"])
        let creation = try await findings(body("        new T(null);", members: members), index: index)
        XCTAssertEqual(creation, ["null-argument"])
        let fine = try await findings(body("        take(k, null);\n        new T();", members: members), index: index)
        XCTAssertEqual(fine, [])
    }

    func testAnOverloadedMethodOfTheSameFileIsNotGuessed() async throws {
        let index = try await index(sources: [objectLib])
        let members = "    void take(@NonNull String x) {}\n    void take(Integer x) {}\n"
        let found = try await findings(body("        take(null);", members: members), index: index)
        XCTAssertEqual(found, [], "two methods of one arity: either may be meant")
    }

    // MARK: A dependency (class files)

    func testCompiledParametersOfADependencyAreRead() async throws {
        let holder = try await JavaAnnotatedLibraryFixture.compile("p.Holder", in: scratch)
        let index = try await index(sources: [objectLib], stubs: [holder])
        func run(_ statements: String) async throws -> [String] {
            try await findings("import p.Holder;\nclass T {\n    int f(Holder h, String k) {\n\(statements)\n        return 0;\n    }\n}\n", index: index)
        }
        let creation = try await run("        new Holder(null);")
        XCTAssertEqual(creation, ["null-argument"])
        let first = try await run("        h.take(null, k, k, 1);")
        XCTAssertEqual(first, ["null-argument"])
        let nullableSecond = try await run("        h.take(k, null, null, 1);")
        XCTAssertEqual(nullableSecond, [], "@Nullable and unannotated parameters accept null")
        let typed = try await run("        h.takeTyped(null, k);")
        XCTAssertEqual(typed, [])
        let array = try await run("        h.takeArray(null);")
        XCTAssertEqual(array, [], "@NotNull on a String[] parameter may mean the elements")
    }
}
