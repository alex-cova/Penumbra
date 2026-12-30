import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Java 25 syntax: module imports (JEP 511) and statements before `this(…)`/`super(…)` (JEP 513).
final class JavaModernSyntaxTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required(indexingJDK: true)

    private let source = """
    package p;

    import module java.base;

    class Child extends Parent {
        private final List<String> names = new ArrayList<>();

        Child(int size) {
            if (size < 0) {
                throw new IllegalArgumentException();
            }
            var doubled = size * 2;
            super(doubled);
            names.add(Objects.toString(doubled));
        }

        Child() {
            var one = 1;
            this(one);
        }
    }

    class Parent {
        Parent(int size) {}
    }
    """

    func testJava25SyntaxParses() throws {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        XCTAssertFalse(tree.rootNode.hasError)
    }

    func testAModuleImportIsReadAsOne() throws {
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let entry = try XCTUnwrap(JavaImportList(tree: tree).entries.first)
        XCTAssertTrue(entry.isModule)
        XCTAssertEqual(entry.qualifiedName, "java.base")
    }

    func testAModuleImportsTypesAreResolvedAndKept() async throws {
        try fixture.add("p/Child.java", source)
        let environment = try await fixture.build()
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let context = try XCTUnwrap(JavaInspectionContext(
            source: source, tree: tree, url: fixture.url("p/Child.java"), index: environment.index
        ))
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: fixture.url("p/Child.java"))
        let resolution = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: 0)
        let list = await JavaTypeResolver.resolve(
            .unresolved(simpleName: "ArrayList", arguments: []), context: resolution, index: environment.index
        )
        XCTAssertEqual(list.erasedQualifiedName, "java.util.ArrayList")
        let findings = await JavaInspectionRunner.runTyped(context: context, enabled: [.unresolvedMember, .ambiguousImport])
        XCTAssertTrue(findings.isEmpty, "\(findings)")
    }

    func testOptimizeImportsKeepsAModuleImport() {
        let organized = JavaImportOrganizer.edits(in: """
        import java.util.List;
        import module java.base;

        class T {
            List<String> names;
        }
        """)
        XCTAssertFalse(organized.contains { $0.replacement.contains("modulejava") }, "\(organized)")
        XCTAssertTrue(organized.isEmpty || organized.contains { $0.replacement.contains("import module java.base;") }, "\(organized)")
    }
    func testALibraryModulesImportResolvesItsTypes() async throws {
        let environment = try ParityTestSupport.requireEnvironment()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("module-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        let classes = root.appendingPathComponent("classes")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("com/lib/api"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: classes, withIntermediateDirectories: true)
        try "package com.lib.api; public class Greeting { public String text() { return \"hi\"; } }"
            .write(to: src.appendingPathComponent("com/lib/api/Greeting.java"), atomically: true, encoding: .utf8)
        try "module com.example.lib { exports com.lib.api; }"
            .write(to: src.appendingPathComponent("module-info.java"), atomically: true, encoding: .utf8)
        let javac = try XCTUnwrap(environment.jdk.javac)
        let jar = environment.jdk.home.appendingPathComponent("bin/jar")
        try run(javac, ["-d", classes.path, src.appendingPathComponent("module-info.java").path, src.appendingPathComponent("com/lib/api/Greeting.java").path])
        try run(jar, ["--create", "--file", root.appendingPathComponent("lib.jar").path, "-C", classes.path, "."])

        let jarURL = root.appendingPathComponent("lib.jar")
        let stubs = try JarRoot(jarURL: jarURL).readStubs()
        let shard = root.appendingPathComponent("jar.idx")
        try JavaIndexShardWriter().write(stubs, stamp: JavaStamp(url: jarURL) ?? JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 2, reader: try JavaIndexShardReader(url: shard))])
        let source = """
        package app;
        import module com.example.lib;
        class Use { Greeting greeting; }
        """
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: root.appendingPathComponent("app/Use.java"))
        let resolution = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: 0)
        let resolved = await JavaTypeResolver.resolve(
            .unresolved(simpleName: "Greeting", arguments: []), context: resolution, index: index
        )
        XCTAssertEqual(resolved.erasedQualifiedName, "com.lib.api.Greeting")
        // A package the module does not export is not provided by the module import.
        let hidden = JavaClassStub(
            binaryName: "com.lib.internal.Secret", qualifiedName: "com.lib.internal.Secret", simpleName: "Secret",
            packageName: "com.lib.internal", kind: .classKind, modifiers: [.publicFlag], origin: .jar(jarURL)
        )
        XCTAssertFalse(JavaModuleImports.isProvided(hidden, by: ["com.example.lib"]))
    }

    func testAnAutomaticModuleNameFromTheManifestIsRecognized() async throws {
        let environment = try ParityTestSupport.requireEnvironment()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-module-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("p"), withIntermediateDirectories: true)
        let jarURL = root.appendingPathComponent("lib.jar")
        let manifest = root.appendingPathComponent("manifest.txt")
        try "Automatic-Module-Name: com.example.auto\n"
            .write(to: manifest, atomically: true, encoding: .utf8)
        try "package p; public class Auto { }".write(to: root.appendingPathComponent("Auto.java"), atomically: true, encoding: .utf8)
        try "package p; public class Marker { }".write(to: root.appendingPathComponent("Marker.java"), atomically: true, encoding: .utf8)
        let javac = try XCTUnwrap(environment.jdk.javac)
        let jar = environment.jdk.home.appendingPathComponent("bin/jar")
        try run(javac, ["-d", root.appendingPathComponent("classes").path, root.appendingPathComponent("Auto.java").path, root.appendingPathComponent("Marker.java").path])
        try run(jar, ["--create", "--file", jarURL.path, "--manifest", manifest.path, "-C", root.appendingPathComponent("classes").path, "."])
        let source = "package app; import module com.example.auto; class Use { Auto auto; }"
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let fileStubs = JavaSourceStubBuilder.build(tree: tree, url: root.appendingPathComponent("app/Use.java"))
        let resolution = JavaCompletionProvider.resolutionContext(in: tree, fileStubs: fileStubs, atByteOffset: 0)
        let jarStubs = try JarRoot(jarURL: jarURL).readStubs()
        let shard = root.appendingPathComponent("jar.idx")
        try JavaIndexShardWriter().write(jarStubs, stamp: JavaStamp(url: jarURL) ?? JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 2, reader: try JavaIndexShardReader(url: shard))])
        let resolved = await JavaTypeResolver.resolve(
            .unresolved(simpleName: "Auto", arguments: []), context: resolution, index: index
        )
        XCTAssertEqual(resolved.erasedQualifiedName, "p.Auto")
    }

    private func run(_ executable: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, output)
    }

}
