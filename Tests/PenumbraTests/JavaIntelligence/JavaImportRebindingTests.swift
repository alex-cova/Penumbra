import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Optimize Imports must not introduce an `import p.*;` that changes what a name in the file means.
final class JavaImportRebindingTests: XCTestCase {
    private lazy var fixture = JavaReferenceFixture.required()

    func testAStarImportDoesNotHandANameToTheFilesOwnPackage() async throws {
        try fixture.add("p/Node.java", """
        package p;
        public class Node {
            public static String where() { return "p"; }
        }
        """)
        for name in ["A", "B", "C", "D"] {
            try fixture.add("q/\(name).java", "package q;\npublic class \(name) {}\n")
        }
        try fixture.add("q/Node.java", """
        package q;
        public class Node {
            public static String where() { return "q"; }
        }
        """)
        try fixture.add("p/Main.java", """
        package p;

        import q.A;
        import q.B;
        import q.C;
        import q.D;
        import q.Node;

        public class Main {
            public static void main(String[] args) {
                A a = null;
                B b = null;
                C c = null;
                D d = null;
                System.out.println(Node.where() + a + b + c + d);
            }
        }
        """)
        let before = try JavaBehaviorProbe.output(of: fixture.sources, mainClass: "p.Main")

        let environment = try await fixture.build()
        let source = try XCTUnwrap(fixture.sources["p/Main.java"])
        let unsafe = await JavaImportConflicts.unsafeStarContainers(in: source, index: environment.index)
        let edits = JavaImportOrganizer.edits(in: source, unsafeStarContainers: unsafe)
        var files = fixture.sources
        files["p/Main.java"] = try WorkspaceEdit.apply(edits, to: source)

        XCTAssertEqual(try JavaBehaviorProbe.output(of: files, mainClass: "p.Main"), before, files["p/Main.java"]!)
    }
}
