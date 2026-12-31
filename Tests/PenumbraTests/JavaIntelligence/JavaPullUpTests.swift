import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaPullUpTests: XCTestCase {
    private var fixture: JavaReferenceFixture!
    private var markers: [String: Int] = [:]

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
        markers = [:]
    }

    private func add(_ name: String, _ marked: String) throws {
        if let marker = marked.range(of: "€") {
            markers[name] = marked.utf16.distance(from: marked.utf16.startIndex, to: marker.lowerBound.samePosition(in: marked.utf16)!)
        }
        try fixture.add(name, marked)
    }

    private func plan(file: String) async throws -> (WorkspaceEditPlan, JavaReferenceEnvironment) {
        let environment = try await fixture.build()
        let source = try XCTUnwrap(fixture.sources[file])
        let plan = await JavaPullUp.plan(
            source: source, caretOffset: try XCTUnwrap(markers[file]), url: fixture.url(file),
            index: environment.index, isReadOnly: { _ in false }
        )
        return (plan, environment)
    }

    func testPullingUpAMethodMovesItToTheSuperclassAndKeepsBehavior() async throws {
        try add("p/Base.java", """
        package p;
        public class Base {
            protected int total;
            int base() { return 1; }
        }
        """)
        try add("p/Child.java", """
        package p;
        public class Child extends Base {
            int €add(int n) { total += n; return total + base(); }
        }
        """)
        try add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) {
                Child c = new Child();
                System.out.println(c.add(2) + ":" + c.add(3));
            }
        }
        """)
        let (plan, _) = try await plan(file: "p/Child.java")
        XCTAssertNil(plan.blockingError, plan.blockingError ?? "")
        let changed = try assertBehaviorPreserved(plan, fixture: fixture)
        let base = try XCTUnwrap(changed["p/Base.java"])
        let child = try XCTUnwrap(changed["p/Child.java"])
        XCTAssertTrue(base.contains("int add(int n) { total += n; return total + base(); }"), base)
        XCTAssertFalse(child.contains("add(int n)"), child)
        XCTAssertEqual(parses(base), true, base)
        XCTAssertEqual(parses(child), true, child)
    }

    func testPullingUpAMethodCopiesNeededImports() async throws {
        try add("p/Base.java", "package p;\npublic class Base {\n    int base() { return 1; }\n}\n")
        try add("p/Child.java", """
        package p;
        import java.util.List;
        public class Child extends Base {
            List<String> €names() { return List.of("a"); }
        }
        """)
        let (plan, _) = try await plan(file: "p/Child.java")
        XCTAssertNil(plan.blockingError, plan.blockingError ?? "")
        let result = try apply(plan)
        let base = try XCTUnwrap(result["p/Base.java"])
        XCTAssertTrue(base.contains("import java.util.List;"), base)
        XCTAssertTrue(base.contains("List<String> names()"), base)
    }

    func testEachUnsafeMemberIsRefused() async throws {
        try add("p/Base.java", """
        package p;
        public class Base {
            void dup(int n) {}
        }
        """)
        let cases: [(String, String)] = [
            ("private", "    private void €secret() {}"),
            ("override", "    @Override void €taken() {}"),
            ("duplicate", "    void €dup(int n) {}"),
            ("super", "    int €callsSuper() { return super.hashCode(); }"),
            ("privateField", "    private int hidden;\n    int €usesHidden() { return hidden; }")
        ]
        try add("p/Marker.java", "package p;\npublic class Marker {}\n")
        for (label, declaration) in cases {
            let base = fixture.url("p/Base.java").deletingLastPathComponent().appendingPathComponent("Base\(label).java")
            let child = fixture.url("p/Child.java").deletingLastPathComponent().appendingPathComponent("Child\(label).java")
            let typeName = "Child\(label)"
            let baseText = "package p;\npublic class Base {\n    void dup(int n) {}\n}\n"
            let childText = "package p;\npublic class \(typeName) extends Base {\n\(declaration)\n}\n"
            try baseText.write(to: base, atomically: true, encoding: .utf8)
            try childText.write(to: child, atomically: true, encoding: .utf8)
            let marked = childText
            let offset = marked.range(of: "€")!.lowerBound.utf16Offset(in: marked)
            let source = marked.replacingOccurrences(of: "€", with: "")
            let environment = try await fixture.build()
            let plan = await JavaPullUp.plan(
                source: source, caretOffset: offset, url: child, index: environment.index, isReadOnly: { _ in false }
            )
            XCTAssertNotNil(plan.blockingError, "\(label) should be refused: \(plan.entries.map(\.description))")
        }
    }

    private func apply(_ plan: WorkspaceEditPlan) throws -> [String: String] {
        let edit = plan.workspaceEdit()
        var result: [String: String] = [:]
        for url in edit.changes.keys {
            var text = try String(contentsOf: url, encoding: .utf8) as NSString
            for change in edit.orderedEdits(for: url) {
                let length = change.range.end.utf16Offset - change.range.start.utf16Offset
                text = text.replacingCharacters(in: NSRange(location: change.range.start.utf16Offset, length: length), with: change.replacement) as NSString
            }
            let prefix = fixture.root.standardizedFileURL.path + "/"
            result[url.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "")] = text as String
        }
        return result
    }

    private func parses(_ source: String) -> Bool {
        guard let tree = JavaSyntaxParser().parse(source) else { return false }
        return !containsError(tree.rootNode)
    }

    private func containsError(_ node: SyntaxNode) -> Bool {
        if node.type == "ERROR" || node.isMissing { return true }
        return node.children.contains(where: containsError)
    }
}
