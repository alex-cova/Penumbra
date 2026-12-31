import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaFindUsagesProviderTests: XCTestCase {
    private func makeProvider(
        _ fixture: JavaReferenceFixture, nameIndex: JavaNameIndex? = nil, roots: [URL]? = nil,
        model: JavaGradleProjectModel? = nil, paths: JavaIndexPaths? = nil
    ) async throws -> JavaFindUsagesProvider {
        let environment = try await fixture.build(gradleModel: model, indexPaths: paths)
        let provider = JavaFindUsagesProvider(
            index: environment.index, indexPaths: paths ?? JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            nameIndex: nameIndex
        )
        await provider.setProjectRoots(roots ?? [fixture.root])
        if let model, let paths { await provider.setSourceSetClasspath(model, indexPaths: paths) }
        return provider
    }

    private func usageLines(_ provider: JavaFindUsagesProvider, _ fixture: JavaReferenceFixture) async throws -> [String] {
        let caret = try XCTUnwrap(fixture.caretLocation)
        let usages = await provider.findUsages(
            source: try XCTUnwrap(fixture.sources[caret.file]), url: fixture.url(caret.file), utf16Offset: caret.utf16Offset
        )
        return fixture.lines(usages)
    }

    func testClassUsagesAcrossFilesExcludeTheDeclaration() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("p/Foo.java", "package p; public class €Foo { }")
        try fixture.add("p/A.java", "package p; class A { Foo f; }")
        try fixture.add("p/B.java", "package p; class B { Foo make() { return new Foo(); } }")
        try fixture.add("p/C.java", "package p; class C { int Fooish; }")
        let provider = try await makeProvider(fixture)
        let lines = try await usageLines(provider, fixture)
        XCTAssertEqual(lines.count, 3)
        XCTAssertFalse(lines.contains { $0.hasPrefix("C.java") })
        XCTAssertFalse(lines.contains { $0.contains("public class") })
    }

    func testOverloadSiblingsAreExcluded() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("A.java", "class A { void €put(Foo f) {} void put(Bar b) {} }\nclass Foo {}\nclass Bar {}")
        try fixture.add("U.java", "class U { void go(A a, Foo f, Bar b) { a.put(f); a.put(b); a.put(f); } }")
        let provider = try await makeProvider(fixture)
        let caret = try XCTUnwrap(fixture.caretLocation)
        let usages = await provider.findUsages(
            source: try XCTUnwrap(fixture.sources[caret.file]), url: fixture.url(caret.file), utf16Offset: caret.utf16Offset
        )
        XCTAssertEqual(usages.count, 2)
        XCTAssertTrue(usages.allSatisfy { $0.kind == .call })
    }

    func testFieldUsagesIncludeReadsAndWrites() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("A.java", "class A { int €count; void inc() { count++; } int get() { return count; } }")
        try fixture.add("B.java", "class B { int peek(A a) { return a.count; } }")
        let provider = try await makeProvider(fixture)
        let lines = try await usageLines(provider, fixture)
        XCTAssertEqual(lines.count, 3)
    }

    func testLocalUsagesStayInFile() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("A.java", "class A { void go() { int €n = 1; n++; System.out.println(n); } }")
        try fixture.add("B.java", "class B { void go() { int n = 1; n++; } }")
        let provider = try await makeProvider(fixture)
        let lines = try await usageLines(provider, fixture)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("A.java") })
    }

    func testOverrideFamilyIsFollowedFromTheBaseMethod() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("Base.java", "abstract class Base { abstract void €run(); }")
        try fixture.add("Impl.java", "class Impl extends Base { void run() {} }")
        try fixture.add("U.java", "class U { void go(Base b, Impl i) { b.run(); i.run(); } }")
        let provider = try await makeProvider(fixture)
        let caret = try XCTUnwrap(fixture.caretLocation)
        let usages = await provider.findUsages(
            source: try XCTUnwrap(fixture.sources[caret.file]), url: fixture.url(caret.file), utf16Offset: caret.utf16Offset
        )
        XCTAssertEqual(usages.filter { $0.url.lastPathComponent == "U.java" }.count, 2)
    }

    // MARK: - Implementations in the same list

    private func locations(_ provider: JavaFindUsagesProvider, _ fixture: JavaReferenceFixture) async throws -> [Location] {
        let caret = try XCTUnwrap(fixture.caretLocation)
        let text = try XCTUnwrap(fixture.sources[caret.file])
        let position = JavaNavigationText.position(utf16Offset: caret.utf16Offset, in: text)
        let document = Document(
            url: fixture.url(caret.file), displayName: caret.file, contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 10, height: 10), languageIdentifier: "java"
        )
        let context = NavigationContext(document: document, cursor: document.cursor, selection: document.selection, kind: .references)
        switch await provider.provide(context: context) {
        case .single(let location)?: return [location]
        case .multiple(let all)?: return all
        default: return []
        }
    }

    private func addProcessorProject(_ fixture: JavaReferenceFixture, caretOnInterface: Bool = true) throws {
        try fixture.add("Processor.java", caretOnInterface ? "interface Processor { int €apply(int x); }" : "interface Processor { int apply(int x); }")
        try fixture.add("A.java", "class A implements Processor {\n    public int apply(int x) { return x; }\n}")
        try fixture.add("B.java", "class B implements Processor {\n    public int apply(int x) { return x + 1; }\n}")
        try fixture.add("Shadow.java", "class Shadow { int apply(int x) { return x; } }")
        try fixture.add("U.java", caretOnInterface
            ? "class U { int go(Processor p) { return p.apply(1) + p.apply(2); } }"
            : "class U { int go(Processor p) { return p.€apply(1) + p.apply(2); } }")
    }

    private func summary(_ locations: [Location]) -> [String] {
        locations.map { "\($0.url?.lastPathComponent ?? "?"):\($0.usage?.kindLabel ?? "?")" }
    }

    func testAnInterfaceMethodListsItsImplementationsBesideItsCalls() async throws {
        let fixture = try JavaReferenceFixture()
        try addProcessorProject(fixture)
        let provider = try await makeProvider(fixture)
        let found = try await locations(provider, fixture)
        XCTAssertEqual(summary(found), ["A.java:implementation", "B.java:implementation", "U.java:call", "U.java:call"])
        let implementation = try XCTUnwrap(found.first { $0.url?.lastPathComponent == "A.java" }?.usage)
        XCTAssertEqual(implementation.line, 1)
        XCTAssertEqual((implementation.lineText as NSString).substring(with: implementation.matchRange), "apply")
        XCTAssertTrue(implementation.lineText.contains("public int apply"), implementation.lineText)
        XCTAssertFalse(found.contains { $0.url?.lastPathComponent == "Shadow.java" }, "an unrelated method of the same name")
        XCTAssertFalse(found.contains { $0.url?.lastPathComponent == "Processor.java" }, "the searched declaration itself")
    }

    func testTheSameListFromACall() async throws {
        let fixture = try JavaReferenceFixture()
        try addProcessorProject(fixture, caretOnInterface: false)
        let provider = try await makeProvider(fixture)
        let found = try await locations(provider, fixture)
        XCTAssertEqual(summary(found), ["A.java:implementation", "B.java:implementation", "U.java:call", "U.java:call"])
    }

    func testAnOverrideListsOnlyTheMethodsBelowIt() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("P.java", "interface P { void run(); }")
        try fixture.add("A.java", "class A implements P { public void €run() {} }")
        try fixture.add("A2.java", "class A2 extends A { public void run() {} }")
        let provider = try await makeProvider(fixture)
        let found = try await locations(provider, fixture)
        XCTAssertEqual(summary(found), ["A2.java:implementation"], "not the interface above, not the method itself")
    }

    func testAMethodNobodyOverridesHasNoImplementationRows() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("A.java", "class A { void €run() {} }")
        try fixture.add("U.java", "class U { void go(A a) { a.run(); } }")
        let provider = try await makeProvider(fixture)
        let found = try await locations(provider, fixture)
        XCTAssertEqual(summary(found), ["U.java:call"])
    }

    func testAFieldOrTypeListsNoImplementationRows() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("Shape.java", "interface €Shape {}")
        try fixture.add("Circle.java", "class Circle implements Shape {}")
        try fixture.add("U.java", "class U { Shape s; }")
        let provider = try await makeProvider(fixture)
        let found = try await locations(provider, fixture)
        XCTAssertFalse(summary(found).contains { $0.hasSuffix(":implementation") }, "\(summary(found))")
    }

    func testThePlainUsageListStaysCallsOnlyForInspectionsAndCounts() async throws {
        let fixture = try JavaReferenceFixture()
        try addProcessorProject(fixture)
        let provider = try await makeProvider(fixture)
        let lines = try await usageLines(provider, fixture)
        XCTAssertEqual(lines.count, 2, "\(lines)")
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("U.java") }, "\(lines)")
    }

    func testNoSymbolYieldsNoResult() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("A.java", "class A { €}")
        let provider = try await makeProvider(fixture)
        let lines = try await usageLines(provider, fixture)
        XCTAssertTrue(lines.isEmpty)
    }

    func testProvideReturnsLocationsWithUsageInfo() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("Foo.java", "public class €Foo { }")
        try fixture.add("A.java", "class A {\n    Foo f;\n    Foo g;\n}")
        let provider = try await makeProvider(fixture)
        let caret = try XCTUnwrap(fixture.caretLocation)
        let text = try XCTUnwrap(fixture.sources[caret.file])
        let position = TextPosition(line: 0, column: caret.utf16Offset, utf16Offset: caret.utf16Offset)
        let document = Document(
            url: fixture.url(caret.file), displayName: caret.file, contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 10, height: 10), languageIdentifier: "java"
        )
        let context = NavigationContext(document: document, cursor: document.cursor, selection: document.selection, kind: .references)
        XCTAssertTrue(provider.isPrimary(for: context))
        let result = await provider.provide(context: context)
        guard case .multiple(let locations)? = result else { return XCTFail("expected multiple, got \(String(describing: result))") }
        XCTAssertEqual(locations.count, 2)
        let first = try XCTUnwrap(locations.first?.usage)
        XCTAssertEqual(first.line, 1)
        XCTAssertEqual(first.kindLabel, "type")
        XCTAssertEqual((first.lineText as NSString).substring(with: first.matchRange), "Foo")
        XCTAssertFalse(first.isAmbiguous)

        let definitionContext = NavigationContext(document: document, cursor: document.cursor, selection: document.selection, kind: .definition)
        XCTAssertFalse(provider.isPrimary(for: definitionContext))
    }

    func testNameIndexCandidatesAndOverlayForUnsavedBuffer() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("Foo.java", "public class €Foo { }")
        try fixture.add("A.java", "class A { int x; }")
        let nameIndex = JavaNameIndex(paths: JavaIndexPaths(root: fixture.root.appendingPathComponent("names")))
        for await _ in await nameIndex.build(roots: [fixture.root]) {}
        let provider = try await makeProvider(fixture, nameIndex: nameIndex)
        var lines = try await usageLines(provider, fixture)
        XCTAssertTrue(lines.isEmpty)

        let unsaved = "class A { Foo f; }"
        await nameIndex.setOverlay(fixture.url("A.java"), text: unsaved)
        await provider.setOpenBufferLookup { url in
            url.lastPathComponent == "A.java" ? unsaved : nil
        }
        lines = try await usageLines(provider, fixture)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasPrefix("A.java"))
    }

    func testGradleScopedVisibility() async throws {
        let fixture = try JavaReferenceFixture()
        let lib = fixture.root.appendingPathComponent("lib/src/main/java", isDirectory: true)
        let app = fixture.root.appendingPathComponent("app/src/main/java", isDirectory: true)
        let other = fixture.root.appendingPathComponent("other/src/main/java", isDirectory: true)
        try fixture.add("lib/src/main/java/Widget.java", "public class €Widget {}")
        try fixture.add("app/src/main/java/App.java", "class App { Widget w; }")
        try fixture.add("other/src/main/java/Other.java", "class Other { Widget w; }")
        let model = JavaGradleProjectModel(
            formatVersion: 4, gradleVersion: "9.0",
            subprojects: [
                .init(path: ":lib", directory: fixture.root, sourceSets: [.init(name: "main", sourceDirs: [lib])]),
                .init(
                    path: ":app", directory: fixture.root,
                    sourceSets: [.init(name: "main", sourceDirs: [app], projectDependencies: [.init(projectPath: ":lib", sourceSetName: "main")])]
                ),
                .init(path: ":other", directory: fixture.root, sourceSets: [.init(name: "main", sourceDirs: [other])])
            ]
        )
        let paths = JavaIndexPaths(root: fixture.root.appendingPathComponent("index-cache"))
        let provider = try await makeProvider(fixture, roots: [lib, app, other], model: model, paths: paths)
        let lines = try await usageLines(provider, fixture)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasPrefix("App.java"))
    }

    // MARK: - Incremental results

    private func context(_ provider: JavaFindUsagesProvider, _ fixture: JavaReferenceFixture) throws -> NavigationContext {
        let caret = try XCTUnwrap(fixture.caretLocation)
        let text = try XCTUnwrap(fixture.sources[caret.file])
        let position = JavaNavigationText.position(utf16Offset: caret.utf16Offset, in: text)
        let document = Document(
            url: fixture.url(caret.file), displayName: caret.file, contentSnapshot: TextSnapshot(version: 0, text: text),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 10, height: 10), languageIdentifier: "java"
        )
        return NavigationContext(document: document, cursor: document.cursor, selection: document.selection, kind: .references)
    }

    func testStreamYieldsPartialUsagesBeforeTheFinalAnswer() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("Runner.java", "interface Runner { void €run(); }")
        try fixture.add("A.java", {
            var lines = "class A { void go(Runner r) {\n"
            for _ in 0..<12 { lines += "    r.run();\n" }
            return lines + "} }"
        }())
        let provider = try await makeProvider(fixture)
        let navigation = try context(provider, fixture)
        let optionalStream = await provider.stream(context: navigation)
        let stream = try XCTUnwrap(optionalStream)
        var counts: [Int] = []
        for await result in stream {
            counts.append(result.locations.count)
        }
        XCTAssertGreaterThanOrEqual(counts.count, 3, "expected intermediate updates, got \(counts)")
        XCTAssertLessThan(try XCTUnwrap(counts.first), try XCTUnwrap(counts.last), "\(counts)")
        XCTAssertEqual(counts, counts.sorted(), "counts only grow: \(counts)")
        XCTAssertEqual(counts.last, 12)
    }

    func testStreamIsNilForOtherSymbolsAndFallsBackToProvide() async throws {
        let fixture = try JavaReferenceFixture()
        try fixture.add("A.java", "class A { void go() { int €n = 1; n++; System.out.println(n); } }")
        let provider = try await makeProvider(fixture)
        let navigation = try context(provider, fixture)
        let optionalStream = await provider.stream(context: navigation)
        let stream = try XCTUnwrap(optionalStream)
        var last: NavigationResult?
        for await result in stream { last = result }
        let provided = await provider.provide(context: navigation)
        XCTAssertEqual(last?.locations.count, provided?.locations.count)
        XCTAssertEqual(last?.locations.count, 2)
        let definition = NavigationContext(document: navigation.document, cursor: navigation.cursor, selection: navigation.selection, kind: .definition)
        let definitionStream = await provider.stream(context: definition)
        XCTAssertNil(definitionStream)
    }
}
