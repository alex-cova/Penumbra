import EditorIntelligence
@testable import JavaIntelligence
import XCTest

/// Neither adding an import nor Optimize Imports may change what a name in the file means.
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

    func testAddingAnImportNeverHandsANameToTheFilesOwnPackage() async throws {
        try nodes()
        for name in ["A", "B", "C", "D"] {
            try fixture.add("q/\(name).java", "package q;\npublic class \(name) {}\n")
        }
        try fixture.add("p/Main.java", """
        package p;

        import q.A;
        import q.B;
        import q.C;
        import q.Node;

        public class Main {
            public static void main(String[] args) {
                A a = null;
                B b = null;
                C c = null;
                q.D d = null;
                System.out.println(Node.where() + a + b + c + d);
            }
        }
        """)
        let source = try XCTUnwrap(fixture.sources["p/Main.java"])
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let edits = JavaImportOrganizer.editsAdding([("q.D", false)], list: JavaImportList(tree: tree), bytes: tree.sourceBytes)
        try assertSameOutput(afterApplying: edits, to: source)
    }

    func testASingleImportThatAStarDoesNotStandInForIsKept() async throws {
        try nodes()
        try fixture.add("q/A.java", "package q;\npublic class A {}\n")
        try fixture.add("p/Main.java", """
        package p;

        import q.*;
        import q.Node;

        public class Main {
            public static void main(String[] args) {
                A a = null;
                System.out.println(Node.where() + a);
            }
        }
        """)
        let environment = try await fixture.build()
        let source = try XCTUnwrap(fixture.sources["p/Main.java"])
        let unsafe = await JavaImportConflicts.unsafeStarContainers(in: source, index: environment.index)
        let edits = JavaImportOrganizer.edits(in: source, unsafeStarContainers: unsafe)
        try assertSameOutput(afterApplying: edits, to: source)
        let tree = try XCTUnwrap(JavaSyntaxParser().parse(source))
        let added = JavaImportOrganizer.editsAdding(
            [("java.util.List", false)], list: JavaImportList(tree: tree), bytes: tree.sourceBytes
        )
        try assertSameOutput(afterApplying: added, to: source)
    }

    /// `p.Node` and `q.Node`, which print which one a name found.
    private func nodes() throws {
        for package in ["p", "q"] {
            try fixture.add("\(package)/Node.java", """
            package \(package);
            public class Node {
                public static String where() { return "\(package)"; }
            }
            """)
        }
    }

    private func assertSameOutput(
        afterApplying edits: [TextEdit], to source: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let before = try JavaBehaviorProbe.output(of: fixture.sources, mainClass: "p.Main")
        var files = fixture.sources
        files["p/Main.java"] = try WorkspaceEdit.apply(edits, to: source)
        let after = try JavaBehaviorProbe.output(of: files, mainClass: "p.Main")
        XCTAssertEqual(after, before, files["p/Main.java"] ?? "", file: file, line: line)
    }
}
