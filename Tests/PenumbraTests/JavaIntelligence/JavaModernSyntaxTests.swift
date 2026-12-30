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
}
