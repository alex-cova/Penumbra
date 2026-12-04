import XCTest
@testable import JavaIntelligence

/// `@Contract` (JetBrains annotations) on a method of the same file: the clause language, and what the flow analysis does with
/// it at a call.
final class JavaContractTests: XCTestCase {
    // MARK: The clause language

    func testParsesClauses() throws {
        let contract = try XCTUnwrap(JavaContract.parse("null, _ -> fail; !null, _ -> !null; -> new; _ -> param1"))
        XCTAssertEqual(contract.clauses.map(\.effect), [.fail, .notNull, .new, .parameter(1)])
        XCTAssertEqual(contract.clauses[0].arguments, [.null, .any])
        XCTAssertEqual(contract.clauses[2].arguments, [])
        XCTAssertEqual(contract.clauses[0].onlyConstraint?.index, 0)
        XCTAssertEqual(contract.clauses[1].onlyConstraint?.argument, .notNull)
        XCTAssertNil(contract.clauses[2].onlyConstraint)
    }

    func testRefusesWhatItDoesNotUnderstand() {
        XCTAssertNil(JavaContract.parse("maybe -> fail"))
        XCTAssertNil(JavaContract.parse("null -> explode"))
        XCTAssertNil(JavaContract.parse("null fail"))
        XCTAssertNil(JavaContract.parse(""))
    }

    func testReadsTheAnnotationFromADeclaration() throws {
        let source = """
        class T {
            @Contract("null -> fail") void a(Object o) {}
            @Contract(value = "_ -> !null", pure = true) Object b(Object o) { return o; }
            @Contract(pure = true) Object c() { return null; }
            @org.jetbrains.annotations.Contract("-> new") Object d() { return null; }
            Object e() { return null; }
        }
        """
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        var methods: [String: SyntaxNode] = [:]
        var stack = [tree.rootNode]
        while let node = stack.popLast() {
            if node.type == "method_declaration", let name = node.child(byFieldName: "name")?.text { methods[name] = node }
            stack.append(contentsOf: node.namedChildren)
        }
        XCTAssertEqual(JavaContract.of(method: try XCTUnwrap(methods["a"]))?.clauses.first?.effect, .fail)
        XCTAssertEqual(JavaContract.of(method: try XCTUnwrap(methods["b"]))?.clauses.first?.effect, .notNull)
        XCTAssertNil(JavaContract.of(method: try XCTUnwrap(methods["c"])), "pure alone says nothing about values")
        XCTAssertEqual(JavaContract.of(method: try XCTUnwrap(methods["d"]))?.clauses.first?.effect, .new)
        XCTAssertNil(JavaContract.of(method: try XCTUnwrap(methods["e"])))
    }

    // MARK: At a call

    private func findings(_ source: String) throws -> [String] {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: URL(fileURLWithPath: "/nowhere/T.java"), index: JavaIndex()))
        return JavaInspectionRunner.runFlow(context: context, enabled: JavaInspectionRunner.flowRules).map(\.id).sorted()
    }

    private func program(contract: String?, declaration: String, body: String) -> String {
        let annotation = contract.map { "@Contract(\"\($0)\") " } ?? ""
        return "class T {\n    \(annotation)\(declaration)\n    void f(String s, String t) {\n        \(body)\n    }\n}\n"
    }

    func testAFailClauseNarrowsTheArgumentAfterTheCall() throws {
        let body = "check(s); if (s == null) { System.out.println(); }"
        XCTAssertEqual(try findings(program(contract: "null -> fail", declaration: "static void check(Object o) {}", body: body)), ["redundant-null-check"])
        XCTAssertEqual(try findings(program(contract: nil, declaration: "static void check(Object o) {}", body: body)), [])
        // The other argument is not narrowed.
        XCTAssertEqual(try findings(program(contract: "null, _ -> fail", declaration: "static void check(Object o, Object p) {}", body: "check(s, t); if (t == null) { System.out.println(); }")), [])
    }

    func testAnAssertionClauseNarrowsByItsCondition() throws {
        let body = "assertTrue(s != null); if (s == null) { System.out.println(); }"
        XCTAssertEqual(try findings(program(contract: "false -> fail", declaration: "static void assertTrue(boolean b) {}", body: body)), ["redundant-null-check"])
        XCTAssertEqual(try findings(program(contract: nil, declaration: "static void assertTrue(boolean b) {}", body: body)), [])
    }

    func testABooleanClauseNarrowsOnTheBranchTheResultDecides() throws {
        let isNone = "static boolean isNone(Object o) { return o == null; }"
        let nonEmpty = "static boolean has(Object o) { return o != null; }"
        let afterReturn = "if (isNone(s)) { return; } if (s == null) { System.out.println(); }"
        XCTAssertEqual(try findings(program(contract: "null -> true", declaration: isNone, body: afterReturn)), ["redundant-null-check"])
        XCTAssertEqual(try findings(program(contract: nil, declaration: isNone, body: afterReturn)), [])
        let thenBranch = "if (has(s)) { if (s == null) { System.out.println(); } }"
        XCTAssertEqual(try findings(program(contract: "null -> false", declaration: nonEmpty, body: thenBranch)), ["redundant-null-check"])
        // `!null -> false`: a true result means the argument is null.
        let nullOnly = "static boolean isNull(Object o) { return o == null; }"
        XCTAssertEqual(try findings(program(contract: "!null -> false", declaration: nullOnly, body: "if (isNull(s)) { s.length(); }")), ["null-dereference"])
    }

    func testResultClauses() throws {
        let make = "static String make(String a) { return a; }"
        let body = "String x = make(s); if (x == null) { System.out.println(); }"
        XCTAssertEqual(try findings(program(contract: "_ -> !null", declaration: make, body: body)), ["redundant-null-check"])
        XCTAssertEqual(try findings(program(contract: nil, declaration: make, body: body)), [])
        XCTAssertEqual(try findings(program(contract: "-> null", declaration: "static String none() { return null; }", body: "none().length();")), ["null-dereference"])
        // null in, null out: a non-null argument gives a non-null result only through the `!null -> !null` clause.
        let nullIn = "static String trim(String a) { return a; }"
        let known = "String x = trim(\"v\"); if (x == null) { System.out.println(); }"
        XCTAssertEqual(try findings(program(contract: "!null -> !null", declaration: nullIn, body: known)), ["redundant-null-check"])
        XCTAssertEqual(try findings(program(contract: "null -> null", declaration: nullIn, body: known)), [])
        XCTAssertEqual(try findings(program(contract: "!null -> !null", declaration: nullIn, body: "String x = trim(s); if (x == null) { System.out.println(); }")), [])
    }

    // MARK: Another file's methods

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("contracts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private let objectLib = "package java.lang;\npublic class Object { }\npublic class String { public int length() { return 0; } }"
    private let guardLib = """
    package lib;
    public class Guard {
        @Contract("null -> fail") public static void need(Object o) {}
        @Contract("null -> true") public static boolean isNone(Object o) { return o == null; }
        @Contract("_ -> !null") public static String make(String s) { return s; }
        @Contract("null -> fail") public static void over(Object o) {}
        public static void over(Object o, Object p) {}
        @Contract("null -> fail") public static void split(Object o) {}
        @Contract("!null -> fail") public static void split(String o) {}
    }
    """

    private func index(sources: [String]) async throws -> JavaIndex {
        var stubs: [JavaClassStub] = []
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

    private func expect(_ statements: String, _ expected: [String], _ index: JavaIndex, line: UInt = #line) async throws {
        let actual = try await crossFileFindings(statements, index: index)
        XCTAssertEqual(actual, expected, statements, line: line)
    }

    private func crossFileFindings(_ statements: String, index: JavaIndex) async throws -> [String] {
        let source = "import lib.Guard;\nclass T {\n    void f(String s, String t) {\n        \(statements)\n    }\n}\n"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: URL(fileURLWithPath: "/proj/T.java"), index: index))
        await JavaCallNullness.prepare(context: context)
        await JavaFieldNullness.prepare(context: context)
        await JavaCallContracts.prepare(context: context)
        return JavaInspectionRunner.runFlow(context: context, enabled: JavaInspectionRunner.flowRules).map(\.id).sorted()
    }

    func testAStubCarriesItsContractThroughTheShardAndTheHeaderNamesIt() async throws {
        let index = try await index(sources: [objectLib, guardLib])
        let found = await index.classStub(qualifiedName: "lib.Guard")
        let stub = try XCTUnwrap(found)
        XCTAssertEqual(stub.methods.first { $0.name == "need" }?.contract, "null -> fail")
        let names = await index.nullnessNames()
        XCTAssertTrue(names.shards.contractMethods.contains("need"))
        XCTAssertFalse(names.shards.contractMethods.contains("length"))
    }

    func testAContractOnAnotherFilesMethodNarrowsAfterTheCall() async throws {
        let index = try await index(sources: [objectLib, guardLib])
        let check = "if (s == null) { System.out.println(); }"
        try await expect("Guard.need(s); \(check)", ["redundant-null-check"], index)
        try await expect("\(check)", [], index)
        try await expect("if (Guard.isNone(s)) { return; } \(check)", ["redundant-null-check"], index)
        try await expect("String x = Guard.make(s); if (x == null) { System.out.println(); }", ["redundant-null-check"], index)
    }

    func testOnlyAContractEveryReachableOverloadAgreesOnIsUsed() async throws {
        let index = try await index(sources: [objectLib, guardLib])
        let check = "if (s == null) { System.out.println(); }"
        try await expect("Guard.over(s); \(check)", ["redundant-null-check"], index) // the other overload has another arity
        try await expect("Guard.split(s); \(check)", [], index) // overloads that disagree say nothing
    }

    func testAContractInAJarsClassFileIsRead() async throws {
        let jdk = try ParityTestSupport.requireJDK()
        guard let javac = jdk.javac else { throw XCTSkip("No javac") }
        let jar = javac.deletingLastPathComponent().appendingPathComponent("jar")
        guard FileManager.default.isExecutableFile(atPath: jar.path) else { throw XCTSkip("No jar tool") }
        let src = scratch.appendingPathComponent("src/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "package lib;\nimport java.lang.annotation.*;\n@Retention(RetentionPolicy.CLASS)\npublic @interface Contract { String value() default \"\"; boolean pure() default false; }\n"
            .write(to: src.appendingPathComponent("Contract.java"), atomically: true, encoding: .utf8)
        try "package lib;\npublic class Guard {\n @Contract(value = \"null -> fail\", pure = true) public static void need(Object o) {}\n @Contract(\"!null, _ -> !null\") public String pick(String a, String b) { return a; }\n public void plain() {}\n}\n"
            .write(to: src.appendingPathComponent("Guard.java"), atomically: true, encoding: .utf8)
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try runTool(javac, ["-d", out.path, src.appendingPathComponent("Contract.java").path, src.appendingPathComponent("Guard.java").path])
        let jarFile = scratch.appendingPathComponent("lib.jar")
        try runTool(jar, ["cf", jarFile.path, "-C", out.path, "."])
        let stubs = try JarRoot(jarURL: jarFile).readStubs()
        let guardStub = try XCTUnwrap(stubs.first { $0.qualifiedName == "lib.Guard" })
        XCTAssertEqual(guardStub.methods.first { $0.name == "need" }?.contract, "null -> fail")
        XCTAssertEqual(guardStub.methods.first { $0.name == "pick" }?.contract, "!null, _ -> !null")
        XCTAssertNil(guardStub.methods.first { $0.name == "plain" }?.contract)
    }

    private func runTool(_ tool: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}
