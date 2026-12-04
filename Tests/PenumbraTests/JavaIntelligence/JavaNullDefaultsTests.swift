import XCTest
@testable import JavaIntelligence

/// `@NullMarked`, `@NonNullApi` and their kin make every unannotated reference parameter and result of a package or a type
/// non-null: from a class's own annotation, from a `package-info.java` and from a dependency's class files.
final class JavaNullDefaultsTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("null-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func method(_ name: String, in file: JavaSourceFileStubs, of type: String? = nil) throws -> JavaMethodStub {
        let classes = type.map { t in file.classes.filter { $0.simpleName == t } } ?? file.classes
        return try XCTUnwrap(classes.flatMap(\.methods).first { $0.name == name })
    }

    // MARK: Slice 1: a type's own annotation

    func testClassLevelNullMarkedMakesUnannotatedReferencesNonNull() throws {
        let file = JavaSourceStubBuilder.build(source: """
        package p;
        @NullMarked
        class A<T> {
            String f(String s, @Nullable String n, int i, String[] arr, T t, java.util.List<String> l) { return s; }
            <U> void g(U u, Object o) {}
            A(String s) {}
        }
        """, url: URL(fileURLWithPath: "/p/A.java"))
        let f = try method("f", in: file)
        XCTAssertEqual(f.parameters.map(\.nullness), [.nonNull, .nullable, nil, nil, nil, .nonNull])
        XCTAssertEqual(f.returnNullness, .nonNull)
        let g = try method("g", in: file)
        XCTAssertEqual(g.parameters.map(\.nullness), [nil, .nonNull], "a type variable is never defaulted")
        XCTAssertEqual(file.classes[0].methods.first { $0.isConstructor }?.parameters.first?.nullness, .nonNull)
    }

    func testNonNullApiAndTheTwoNarrowAnnotations() throws {
        let file = JavaSourceStubBuilder.build(source: """
        @ParametersAreNonnullByDefault class P { String f(String s) { return s; } }
        @MethodsReturnNonnullByDefault class R { String f(String s) { return s; } }
        @NonNullApi class N { String f(String s) { return s; } }
        class None { String f(String s) { return s; } }
        """, url: URL(fileURLWithPath: "/p/X.java"))
        func shape(_ type: String) throws -> String {
            let m = try method("f", in: file, of: type)
            return "\(m.parameters[0].nullness.map { "\($0)" } ?? "-")/\(m.returnNullness.map { "\($0)" } ?? "-")"
        }
        XCTAssertEqual(try shape("P"), "nonNull/-")
        XCTAssertEqual(try shape("R"), "-/nonNull")
        XCTAssertEqual(try shape("N"), "nonNull/nonNull")
        XCTAssertEqual(try shape("None"), "-/-")
    }

    func testNullUnmarkedResetsAndNestedTypesInherit() throws {
        let file = JavaSourceStubBuilder.build(source: """
        @NullMarked
        class Outer {
            void a(String s) {}
            class Inner { void b(String s) {} }
            @NullUnmarked class Loose { void c(String s) {} class Deeper { void d(String s) {} } }
        }
        """, url: URL(fileURLWithPath: "/p/Outer.java"))
        XCTAssertEqual(try method("a", in: file).parameters[0].nullness, .nonNull)
        XCTAssertEqual(try method("b", in: file).parameters[0].nullness, .nonNull)
        XCTAssertNil(try method("c", in: file).parameters[0].nullness)
        XCTAssertNil(try method("d", in: file).parameters[0].nullness)
    }

    // MARK: Slice 2: package-info.java

    func testPackageInfoDefaultsReachEveryFileOfTheRoot() throws {
        let dir = scratch.appendingPathComponent("p", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "@NonNullApi\npackage p;\n".write(to: dir.appendingPathComponent("package-info.java"), atomically: true, encoding: .utf8)
        try "package p;\npublic class A { public void take(String s) {} }".write(to: dir.appendingPathComponent("A.java"), atomically: true, encoding: .utf8)
        let other = scratch.appendingPathComponent("q", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "package q;\npublic class B { public void take(String s) {} }".write(to: other.appendingPathComponent("B.java"), atomically: true, encoding: .utf8)
        let files = SourceRoot(directory: scratch).readSourceFiles()
        let a = try XCTUnwrap(files.flatMap(\.classes).first { $0.simpleName == "A" })
        let b = try XCTUnwrap(files.flatMap(\.classes).first { $0.simpleName == "B" })
        XCTAssertEqual(a.methods.first?.parameters.first?.nullness, .nonNull)
        XCTAssertNil(b.methods.first?.parameters.first?.nullness, "another package is untouched")
    }

    func testAnOverlayAndAnInspectionSeeASiblingPackageInfo() async throws {
        try "@NullMarked\npackage p;\n".write(to: scratch.appendingPathComponent("package-info.java"), atomically: true, encoding: .utf8)
        let url = scratch.appendingPathComponent("T.java")
        let source = "package p;\nclass T {\n    void take(String s) {}\n    void f() { take(null); }\n}\n"
        try source.write(to: url, atomically: true, encoding: .utf8)
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: url, index: JavaIndex()))
        let found = JavaInspectionRunner.runFlow(context: context, enabled: [.nullArgument, .nullableArgument]).map(\.id)
        XCTAssertEqual(found, ["null-argument"])
        let stubs = JavaSourceStubBuilder.build(tree: tree, url: url, packageDefaults: JavaPackageNullness.defaults(forFileAt: url))
        XCTAssertEqual(try method("take", in: stubs).parameters[0].nullness, .nonNull)
    }

    // MARK: Same-file reading

    func testClassLevelNullMarkedMakesNullArgumentsToItsMethodsAFinding() async throws {
        func run(_ source: String) throws -> [String] {
            let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
            let context = try XCTUnwrap(JavaInspectionContext(source: source, tree: tree, url: URL(fileURLWithPath: "/nowhere/T.java"), index: JavaIndex()))
            return JavaInspectionRunner.runFlow(context: context, enabled: [.nullArgument, .nullableArgument]).map(\.id)
        }
        let marked = "@NullMarked class T {\n void take(String s) {}\n void takeNullable(@Nullable String s) {}\n void f() { take(null); takeNullable(null); }\n}\n"
        XCTAssertEqual(try run(marked), ["null-argument"])
        XCTAssertEqual(try run(marked.replacingOccurrences(of: "@NullMarked ", with: "")), [])
        XCTAssertEqual(try run(marked.replacingOccurrences(of: "@NullMarked ", with: "@NullUnmarked ")), [])
    }

    // MARK: Slice 3: class files

    func testAJarsPackageInfoAndClassAnnotationsApply() throws {
        let jdk = try ParityTestSupport.requireJDK()
        guard let javac = jdk.javac else { throw XCTSkip("No javac") }
        let jar = javac.deletingLastPathComponent().appendingPathComponent("jar")
        guard FileManager.default.isExecutableFile(atPath: jar.path) else { throw XCTSkip("No jar tool") }
        let src = scratch.appendingPathComponent("src/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        func write(_ name: String, _ text: String) throws { try text.write(to: src.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        try write("NonNullApi.java", "package lib;\nimport java.lang.annotation.*;\n@Retention(RetentionPolicy.RUNTIME)\npublic @interface NonNullApi {}\n")
        try write("Nullable.java", "package lib;\nimport java.lang.annotation.*;\n@Retention(RetentionPolicy.RUNTIME)\npublic @interface Nullable {}\n")
        try write("NullMarked.java", "package lib;\nimport java.lang.annotation.*;\n@Retention(RetentionPolicy.RUNTIME)\npublic @interface NullMarked {}\n")
        try write("package-info.java", "@NonNullApi\npackage lib;\n")
        try write("Service.java", "package lib;\npublic class Service<T> {\n public void save(String key, @Nullable String value, int n, T t) {}\n public String name() { return \"\"; }\n public static class Nested { public void m(Object o) {} }\n}\n")
        let sub = scratch.appendingPathComponent("src/lib2", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "package lib2;\n@lib.NullMarked\npublic class Marked { public void m(Object o) {} public static class Inner { public void n(Object o) {} } }\n".write(to: sub.appendingPathComponent("Marked.java"), atomically: true, encoding: .utf8)
        try "package lib2;\npublic class Plain { public void m(Object o) {} }\n".write(to: sub.appendingPathComponent("Plain.java"), atomically: true, encoding: .utf8)
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let files = (try FileManager.default.contentsOfDirectory(atPath: src.path).map { src.appendingPathComponent($0).path })
            + (try FileManager.default.contentsOfDirectory(atPath: sub.path).map { sub.appendingPathComponent($0).path })
        try run(javac, ["-d", out.path] + files)
        let jarFile = scratch.appendingPathComponent("lib.jar")
        try run(jar, ["cf", jarFile.path, "-C", out.path, "."])

        let stubs = try JarRoot(jarURL: jarFile).readStubs()
        func m(_ type: String, _ name: String) throws -> JavaMethodStub {
            try XCTUnwrap(stubs.first { $0.qualifiedName == type }?.methods.first { $0.name == name }, "\(type).\(name)")
        }
        let save = try m("lib.Service", "save")
        XCTAssertEqual(save.parameters.map(\.nullness), [.nonNull, .nullable, nil, nil], "package default; @Nullable wins; primitive and type variable are not defaulted")
        XCTAssertEqual(try m("lib.Service", "name").returnNullness, .nonNull)
        XCTAssertEqual(try m("lib.Service.Nested", "m").parameters[0].nullness, .nonNull)
        XCTAssertEqual(try m("lib2.Marked", "m").parameters[0].nullness, .nonNull)
        XCTAssertEqual(try m("lib2.Marked.Inner", "n").parameters[0].nullness, .nonNull, "a nested class inherits its outer class's marking")
        XCTAssertNil(try m("lib2.Plain", "m").parameters[0].nullness)
        XCTAssertNil(stubs.first { $0.simpleName == "package-info" })
    }

    private func run(_ tool: URL, _ arguments: [String]) throws {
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
