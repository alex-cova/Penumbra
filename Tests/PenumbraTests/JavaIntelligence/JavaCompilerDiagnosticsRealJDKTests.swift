import XCTest
import EditorIntelligence
@testable import JavaIntelligence

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[Diagnostic]] = []
    func append(_ diagnostics: [Diagnostic]) { lock.lock(); stored.append(diagnostics); lock.unlock() }
    var results: [[Diagnostic]] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Runs the real `javac` from an installed JDK; skipped on machines without one.
final class JavaCompilerDiagnosticsRealJDKTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("javac-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func requireJavacJDK() throws -> JDKInstallation {
        let found = try XCTUnwrap(TestJDK.discovered, "No JDK installed") as TestJDK.Found
        guard let jdk = ReleaseFileParser.parse(found.home), jdk.javac != nil else {
            throw XCTSkip("The discovered JDK has no javac")
        }
        return jdk
    }

    private func check(_ text: String, jdk: JDKInstallation) async throws -> [Diagnostic] {
        let file = root.appendingPathComponent("Foo.java")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let service = JavaCompilerDiagnosticsService()
        let box = ResultBox()
        await service.setResultHandler { _, diagnostics in box.append(diagnostics) }
        await service.configure(.init(kind: .plainFolder, jdk: jdk, projectRoot: root, workDirectory: root.appendingPathComponent(".work")))

        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            url: file, displayName: "Foo.java", contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 1, height: 1),
            languageIdentifier: "java"
        )
        await service.compileNow(document)
        let deadline = Date().addingTimeInterval(60)
        while box.results.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return try XCTUnwrap(box.results.first, "javac never reported")
    }

    func testUndefinedSymbolIsReportedAtItsPosition() async throws {
        let jdk = try requireJavacJDK()
        let text = "public class Foo {\n    void m() {\n        Strin x = null;\n    }\n}\n"
        let diagnostics = try await check(text, jdk: jdk)

        XCTAssertEqual(diagnostics.count, 1)
        let diagnostic = try XCTUnwrap(diagnostics.first)
        XCTAssertEqual(diagnostic.severity, .error)
        XCTAssertEqual(diagnostic.range.start.line, 2)
        XCTAssertEqual(diagnostic.range.start.column, 8)
        let range = NSRange(location: diagnostic.range.start.utf16Offset, length: diagnostic.range.end.utf16Offset - diagnostic.range.start.utf16Offset)
        XCTAssertEqual((text as NSString).substring(with: range), "Strin")
        XCTAssertTrue(diagnostic.message.contains("cannot find symbol"))
    }

    func testCleanFileHasNoDiagnostics() async throws {
        let jdk = try requireJavacJDK()
        let diagnostics = try await check("public class Foo {\n    int m() { return 1; }\n}\n", jdk: jdk)
        XCTAssertTrue(diagnostics.isEmpty)
    }

    func testFlowErrorIsStillReportedWithoutGeneratingClasses() async throws {
        let jdk = try requireJavacJDK()
        let diagnostics = try await check("public class Foo {\n    int m() { }\n}\n", jdk: jdk)
        XCTAssertEqual(diagnostics.map(\.message).first?.contains("missing return statement"), true)
    }

    /// The whole cold path with a Gradle model: a source set whose `JavaCompile` passes
    /// `--add-modules` must check clean, or every file using that module gets false
    /// "is not visible" errors. `release 17` keeps the flag load-bearing on newer JDKs (the
    /// incubator of the running release would resolve without it).
    func testGradleAddModulesReachTheRealJavacCheck() async throws {
        let jdk = try requireJavacJDK()
        guard jdk.featureVersion >= 17 else {
            throw XCTSkip("needs a JDK with jdk.incubator.vector")
        }
        let text = """
        import jdk.incubator.vector.IntVector;
        import jdk.incubator.vector.VectorOperators;
        public class Vec {
            static int sum(IntVector v) {
                return v.reduceLanes(VectorOperators.ADD);
            }
        }
        """
        let sourceDir = root.appendingPathComponent("src/main/java", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let file = sourceDir.appendingPathComponent("Vec.java")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let subproject = JavaGradleProjectModel.Subproject(
            path: ":", directory: root, languageLevel: 17,
            sourceSets: [.init(name: "main", sourceDirs: [sourceDir], addModules: ["jdk.incubator.vector"])]
        )
        let model = JavaGradleProjectModel(formatVersion: 8, gradleVersion: "9.0", subprojects: [subproject])

        let service = JavaCompilerDiagnosticsService()
        let box = ResultBox()
        await service.setResultHandler { _, diagnostics in box.append(diagnostics) }
        await service.configure(.init(
            kind: .gradle(model), jdk: jdk, projectRoot: root, workDirectory: root.appendingPathComponent(".work")
        ))
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            url: file, displayName: "Vec.java", contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 1, height: 1),
            languageIdentifier: "java"
        )
        await service.compileNow(document)
        let deadline = Date().addingTimeInterval(60)
        while box.results.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let diagnostics = try XCTUnwrap(box.results.first, "javac never reported")
        XCTAssertTrue(diagnostics.isEmpty, "expected no diagnostics, got \(diagnostics.map(\.message))")
    }
    /// A project dependency's compiled output on the classpath resolves a class whose source is
    /// not on the source path (generated, or a dependency module not opened here).
    func testAProjectDependencyOutputResolvesWithoutItsSource() async throws {
        let jdk = try requireJavacJDK()
        let libSource = root.appendingPathComponent("libsrc/com/lib/Lib.java")
        let libOutput = root.appendingPathComponent("lib/build/classes/java/main")
        try FileManager.default.createDirectory(at: libSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libOutput, withIntermediateDirectories: true)
        let libText = "package com.lib; public class Lib { public static String name() { return \"lib\"; } }"
        try libText.write(to: libSource, atomically: true, encoding: .utf8)
        let javac = try XCTUnwrap(jdk.javac)
        let compile = Process()
        compile.executableURL = javac
        compile.arguments = ["-d", libOutput.path, libSource.path]
        try compile.run()
        compile.waitUntilExit()
        XCTAssertEqual(compile.terminationStatus, 0)

        let appSourceDir = root.appendingPathComponent("app/src/main/java", isDirectory: true)
        try FileManager.default.createDirectory(at: appSourceDir, withIntermediateDirectories: true)
        let text = "package app; class Use { String n() { return com.lib.Lib.name(); } }"
        let file = appSourceDir.appendingPathComponent("Use.java")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let lib = JavaGradleProjectModel.Subproject(
            path: ":lib", directory: root.appendingPathComponent("lib"),
            sourceSets: [.init(name: "main", sourceDirs: [root.appendingPathComponent("lib/src/main/java")], outputDirs: [libOutput])]
        )
        let app = JavaGradleProjectModel.Subproject(
            path: ":app", directory: root.appendingPathComponent("app"),
            sourceSets: [.init(
                name: "main", sourceDirs: [appSourceDir],
                projectDependencies: [.init(projectPath: ":lib", sourceSetName: "main")]
            )]
        )
        let model = JavaGradleProjectModel(formatVersion: 11, gradleVersion: "9.0", subprojects: [app, lib])
        let service = JavaCompilerDiagnosticsService()
        let box = ResultBox()
        await service.setResultHandler { _, diagnostics in box.append(diagnostics) }
        await service.configure(.init(
            kind: .gradle(model), jdk: jdk, projectRoot: root, workDirectory: root.appendingPathComponent(".work2")
        ))
        let position = TextPosition(line: 0, column: 0, utf16Offset: 0)
        let document = Document(
            url: file, displayName: "Use.java", contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position), viewport: Viewport(x: 0, y: 0, width: 1, height: 1),
            languageIdentifier: "java"
        )
        await service.compileNow(document)
        let deadline = Date().addingTimeInterval(60)
        while box.results.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let diagnostics = try XCTUnwrap(box.results.first, "javac never reported")
        XCTAssertTrue(diagnostics.isEmpty, "expected the lib output class to resolve, got \(diagnostics.map(\.message))")
    }

}
