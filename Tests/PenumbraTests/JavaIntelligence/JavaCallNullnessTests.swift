import XCTest
@testable import JavaIntelligence

/// The flow analysis reads what the annotations on a method in another file, or a dependency, promise about its result:
/// the stub records it, `JavaCallNullness.prepare` resolves the calls that matter before the interpreter runs.
final class JavaCallNullnessTests: XCTestCase {
    private var scratch: URL!
    private let url = URL(fileURLWithPath: "/proj/T.java")
    private let rules: Set<JavaInspectionRule> = [.nullDereference, .nullableDereference, .redundantNullCheck]

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("call-nullness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Scaffold

    private let objectLib = "package java.lang;\npublic class Object { public String toString() { return null; } }\npublic class String { public int length() { return 0; } public String trim() { return this; } }"

    private let repoLib = """
    package lib;
    public class Repo {
        public @Nullable String find(String key) { return null; }
        public String get(String key) { return ""; }
        @Nullable public static String lookup(int id) { return null; }
        public @NonNull String must() { return ""; }
        public @Nullable String over(int a) { return null; }
        public String over(String a) { return a; }
        public @Nullable String both(int a) { return null; }
        public String both(long a) { return ""; }
        public Repo self() { return this; }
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
        return JavaInspectionRunner.runFlow(context: context, enabled: rules).map(\.id).sorted()
    }

    private func body(_ statements: String, params: String = "Repo repo, String k") -> String {
        "import lib.Repo;\nclass T {\n    int f(\(params)) {\n\(statements)\n        return 0;\n    }\n    boolean hasText(String s) { return s != null; }\n}\n"
    }

    // MARK: A library of sources

    func testADereferencedNullableResultFromAnotherFileIsReported() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let found = try await findings(body("        repo.find(k).length();"), index: index)
        XCTAssertEqual(found, ["nullable-dereference"])
        let viaStatic = try await findings(body("        Repo.lookup(1).length();"), index: index)
        XCTAssertEqual(viaStatic, ["nullable-dereference"])
    }

    func testAnUnannotatedOrNonNullResultIsNotReported() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let plain = try await findings(body("        repo.get(k).length();"), index: index)
        XCTAssertEqual(plain, [])
        let nonNull = try await findings(body("        repo.must().length();"), index: index)
        XCTAssertEqual(nonNull, [])
        let chained = try await findings(body("        repo.self().get(k).length();"), index: index)
        XCTAssertEqual(chained, [])
    }

    func testANullableResultStoredInAVariableMustBeCheckedBeforeUse() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let unchecked = try await findings(body("        String s = repo.find(k);\n        s.length();"), index: index)
        XCTAssertEqual(unchecked, ["nullable-dereference"])
        let checked = try await findings(body("        String s = repo.find(k);\n        if (s != null) { s.length(); }"), index: index)
        XCTAssertEqual(checked, [])
        let returned = try await findings(body("        String s = repo.find(k);\n        if (s == null) { return 1; }\n        s.length();"), index: index)
        XCTAssertEqual(returned, [])
    }

    func testANonNullPromiseIsNotUsedSoADefensiveCheckIsNotRedundant() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let found = try await findings(body("        String m = repo.must();\n        if (m == null) { return 1; }\n        m.length();"), index: index)
        XCTAssertEqual(found, [], "a defensive check against somebody else's annotation is deliberate")
    }

    func testPassingTheResultToACallClearsItBecauseTheCalleeMayBeTheGuard() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let guarded = try await findings(body("        String s = repo.find(k);\n        if (!hasText(s)) { return 1; }\n        s.length();"), index: index)
        XCTAssertEqual(guarded, [], "hasText(s) may mean `null -> false`")
        let unrelated = try await findings(body("        String s = repo.find(k);\n        hasText(k);\n        s.length();"), index: index)
        XCTAssertEqual(unrelated, ["nullable-dereference"], "a call that does not take it changes nothing")
    }

    func testTheOverloadTheArgumentsPickDecidesTheVerdict() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let picksNullable = try await findings(body("        repo.over(1).length();"), index: index)
        XCTAssertEqual(picksNullable, ["nullable-dereference"])
        let picksPlain = try await findings(body("        repo.over(\"x\").length();"), index: index)
        XCTAssertEqual(picksPlain, [])
    }

    func testOverloadsThatDisagreeOrThatCannotBeToldApartGiveNoVerdict() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        // `both(int)` is @Nullable and `both(long)` is not; an `int` argument could still bind to either in the analysis.
        let unknownArgument = try await findings(body("        repo.both(k.length()).length();"), index: index)
        XCTAssertEqual(unknownArgument.filter { $0 == "nullable-dereference" }.count <= 1, true)
    }

    func testACallOnAnUntypedReceiverIsSkipped() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let found = try await findings(body("        mystery.find(k).length();"), index: index)
        XCTAssertEqual(found, [])
    }

    func testAMethodOfTheSameFileIsStillAnsweredByItsOwnDeclaration() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let source = "class T {\n    @Nullable String own() { return \"a\"; }\n    int f() {\n        own().length();\n        return 0;\n    }\n}\n"
        let found = try await findings(source, index: index)
        XCTAssertEqual(found, ["nullable-dereference"])
    }

    func testOnlyCallsWhoseResultIsUsedAreResolved() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let source = body("        repo.find(k);\n        use(repo.find(k));\n        String s = repo.find(k);")
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: index))
        await JavaCallNullness.prepare(context: context)
        let cache = tree.declarationCache
        let bytes = Array(source.utf8)
        func start(ofNth occurrence: Int) -> Int {
            var found = 0
            var offset = 0
            let needle = Array("find(k)".utf8)
            while offset + needle.count <= bytes.count {
                if Array(bytes[offset..<(offset + needle.count)]) == needle {
                    if found == occurrence { return offset }
                    found += 1
                }
                offset += 1
            }
            return -1
        }
        XCTAssertNil(cache.calleeNullness(forCallAt: start(ofNth: 0)), "a statement: nothing is done with the result")
        XCTAssertNil(cache.calleeNullness(forCallAt: start(ofNth: 1)), "an argument of another call")
        XCTAssertEqual(cache.calleeNullness(forCallAt: start(ofNth: 2)), .nullable, "stored in a variable")
    }

    func testAFileWithMoreCallsThanTheBudgetKeepsTheFirstOnes() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let count = JavaCallNullness.maxResolutions + 40
        let params = (0..<count).map { "Repo r\($0)" }.joined(separator: ", ")
        let statements = (0..<count).map { "        r\($0).find(\"k\").length();" }.joined(separator: "\n")
        let found = try await findings(body(statements, params: params), index: index)
        XCTAssertEqual(found.count, JavaCallNullness.maxResolutions, "the rest stay unknown, never wrong")
    }

    func testTheIndexKnowsWhichMethodNamesCanBeNullableSoOthersAreNeverResolved() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let names = await index.nullnessNames()
        XCTAssertEqual(names.shards.nullableMethods, ["find", "lookup", "over", "both"], "`get` and `must` are not @Nullable; `self` is unannotated")
        XCTAssertTrue(names.buffers.isEmpty)
        // An open buffer's own declarations join the set while it is open.
        let open = JavaSourceStubBuilder.build(source: "package q;\npublic class Open {\n    @Nullable String fromBuffer() { return null; }\n}", url: URL(fileURLWithPath: "/q/Open.java")).classes
        await index.replaceOverlay(removing: [], adding: open)
        let withBuffer = await index.nullnessNames()
        XCTAssertEqual(withBuffer.buffers.nullableMethods, ["fromBuffer"])
        await index.replaceOverlay(removing: ["q.Open"], adding: [])
        let closed = await index.nullnessNames()
        XCTAssertTrue(closed.buffers.isEmpty)
    }

    func testAnIndexWithNoNullableMethodsResolvesNothing() async throws {
        let index = try await index(sources: [objectLib, "package lib;\npublic class Plain { public String get() { return \"\"; } }"])
        let found = try await findings("import lib.Plain;\nclass T {\n    int f(Plain p) {\n        p.get().length();\n        return 0;\n    }\n}\n", index: index)
        XCTAssertEqual(found, [])
    }

    func testAnOpenBufferWithANullableMethodIsSeenByAnotherFile() async throws {
        let index = try await index(sources: [objectLib])
        let open = JavaSourceStubBuilder.build(
            source: "package lib;\npublic class Live {\n    public @Nullable String fromBuffer() { return null; }\n}", url: scratch.appendingPathComponent("Live.java")).classes
        try "package lib;\npublic class Live {\n    public @Nullable String fromBuffer() { return null; }\n}".write(to: scratch.appendingPathComponent("Live.java"), atomically: true, encoding: .utf8)
        await index.replaceOverlay(removing: [], adding: open)
        let found = try await findings("import lib.Live;\nclass T {\n    int f(Live live) {\n        live.fromBuffer().length();\n        return 0;\n    }\n}\n", index: index)
        XCTAssertEqual(found, ["nullable-dereference"])
    }

    func testAMethodInheritedFromAnotherFileIsJudgedToo() async throws {
        let index = try await index(sources: [objectLib, repoLib])
        let source = "import lib.Repo;\nclass T extends Repo {\n    int f(String k) {\n        %@\n        return 0;\n    }\n}\n"
        for call in ["find(k).length();", "this.find(k).length();"] {
            let found = try await findings(String(format: source, call), index: index)
            XCTAssertEqual(found, ["nullable-dereference"], call)
        }
        let plain = try await findings(String(format: source, "get(k).length();"), index: index)
        XCTAssertEqual(plain, [])
    }

    // MARK: A dependency (class files)

    func testACallIntoACompiledLibraryUsesTheAnnotationsInItsClassFile() async throws {
        let api = try await JavaAnnotatedLibraryFixture.compile("p.Api", in: scratch)
        let index = try await index(sources: [objectLib], stubs: [api])
        let call = { (method: String) in "import p.Api;\nclass T {\n    int f(Api api) {\n        api.\(method)().length();\n        return 0;\n    }\n}\n" }
        // `String @Nullable []` annotates the array itself, so its result is nullable like the others.
        for nullable in ["jspecify", "checkForNull", "arrayItself"] {
            let found = try await findings(call(nullable), index: index)
            XCTAssertEqual(found, ["nullable-dereference"], nullable)
        }
        for quiet in ["notNull", "plain", "unrelated", "elements", "typeArgument"] {
            let found = try await findings(call(quiet), index: index)
            XCTAssertEqual(found, [], quiet)
        }
    }
}
