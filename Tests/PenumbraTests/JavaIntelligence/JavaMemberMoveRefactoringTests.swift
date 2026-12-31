import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaMemberMoveRefactoringTests: XCTestCase {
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

    private func context(_ file: String, environment: JavaReferenceEnvironment) throws -> (String, Int, URL) {
        (
            try XCTUnwrap(fixture.sources[file]),
            try XCTUnwrap(markers[file]),
            fixture.url(file)
        )
    }

    private func apply(_ plan: WorkspaceEditPlan) throws -> [String: String] {
        let edit = plan.workspaceEdit()
        var result = fixture.sources
        let prefix = fixture.root.standardizedFileURL.path + "/"
        func key(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
        }
        for creation in edit.fileCreations { result[key(creation.url)] = creation.contents }
        for url in edit.affectedURLs {
            let name = key(url)
            guard let original = result[name] else { continue }
            var text = original as NSString
            for change in edit.orderedEdits(for: url) {
                let length = change.range.end.utf16Offset - change.range.start.utf16Offset
                text = text.replacingCharacters(in: NSRange(location: change.range.start.utf16Offset, length: length), with: change.replacement) as NSString
            }
            result[name] = text as String
        }
        for rename in edit.fileRenames {
            if let moved = result.removeValue(forKey: key(rename.from)) {
                result[key(rename.to)] = moved
            }
        }
        for deletion in edit.fileDeletions { result.removeValue(forKey: key(deletion)) }
        return result
    }

    // MARK: - Push Down

    func testPushDownMovesAMethodIntoTheDirectSubclassAndPreservesBehavior() async throws {
        try add("p/Base.java", """
        package p;
        public abstract class Base {
            protected abstract int base();
            int €step(int n) { return n + 1; }
        }
        """)
        try add("p/Child.java", """
        package p;
        public class Child extends Base {
            protected int base() { return 10; }
            int run() { return step(base()); }
        }
        """)
        try add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) { System.out.println(new Child().run()); }
        }
        """)
        let environment = try await fixture.build()
        let (source, caret, url) = try context("p/Base.java", environment: environment)
        let plan = await JavaPushDown.plan(
            source: source, caretOffset: caret, url: url, index: environment.index,
            environment: environment, roots: [fixture.root], isReadOnly: { _ in false }
        )
        XCTAssertNil(plan.blockingError, plan.blockingError ?? "")
        let changed = try assertBehaviorPreserved(plan, fixture: fixture)
        let base = try XCTUnwrap(changed["p/Base.java"])
        let child = try XCTUnwrap(changed["p/Child.java"])
        XCTAssertFalse(base.contains("step(int n)"), base)
        XCTAssertTrue(child.contains("int step(int n) { return n + 1; }"), child)
        XCTAssertTrue(base.contains("protected abstract int base();"), base)
    }

    func testPushDownRefusesWhenTheMemberIsUsedOutsideTheSubclass() async throws {
        try add("p/Base.java", """
        package p;
        public abstract class Base {
            int €step() { return 1; }
        }
        """)
        try add("p/Child.java", "package p;\npublic class Child extends Base {}\n")
        try add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) { Base b = new Child(); System.out.println(b.step()); }
        }
        """)
        let environment = try await fixture.build()
        let (source, caret, url) = try context("p/Base.java", environment: environment)
        let plan = await JavaPushDown.plan(
            source: source, caretOffset: caret, url: url, index: environment.index,
            environment: environment, roots: [fixture.root], isReadOnly: { _ in false }
        )
        XCTAssertNotNil(plan.blockingError)
        XCTAssertTrue(plan.blockingError?.contains("outside") == true, plan.blockingError ?? "")
    }

    // MARK: - Move Members

    func testMoveMembersMovesAMethodBetweenClassesAndPreservesBehavior() async throws {
        try add("p/A.java", """
        package p;
        public class A {
            int keep() { return 1; }
            int €answer(int n) { return n * 2; }
        }
        """)
        try add("p/B.java", "package p;\npublic class B {\n}\n")
        try add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) { System.out.println(new B().answer(21)); }
        }
        """)
        let environment = try await fixture.build()
        let (source, caret, url) = try context("p/A.java", environment: environment)
        let plan = await JavaMoveMembers.plan(
            source: source, caretOffset: caret, url: url, targetName: "B", index: environment.index,
            environment: environment, isReadOnly: { _ in false }
        )
        XCTAssertNil(plan.blockingError, plan.blockingError ?? "")
        let changed = try apply(plan)
        let a = try XCTUnwrap(changed["p/A.java"])
        let b = try XCTUnwrap(changed["p/B.java"])
        XCTAssertFalse(a.contains("answer(int n)"), a)
        XCTAssertTrue(b.contains("int answer(int n) { return n * 2; }"), b)
        let after = try JavaBehaviorProbe.output(of: changed, mainClass: "p.Main")
        XCTAssertEqual(after.trimmingCharacters(in: .whitespacesAndNewlines), "42")
    }

    func testMoveMembersRefusesWhenTheMemberUsesOldClassState() async throws {
        try add("p/A.java", """
        package p;
        public class A {
            private int count;
            int €bump() { return count++; }
        }
        """)
        try add("p/B.java", "package p;\npublic class B {}\n")
        let environment = try await fixture.build()
        let (source, caret, url) = try context("p/A.java", environment: environment)
        let plan = await JavaMoveMembers.plan(
            source: source, caretOffset: caret, url: url, targetName: "B", index: environment.index,
            environment: environment, isReadOnly: { _ in false }
        )
        XCTAssertNotNil(plan.blockingError)
    }

    // MARK: - Extract Superclass

    func testExtractSuperclassMovesInstanceMembersAndPreservesBehavior() async throws {
        try add("p/Sub.java", """
        package p;
        public class €Sub {
            protected int multiplier = 2;
            public int value(int n) { return n * multiplier; }
            public static int helper() { return 7; }
        }
        """)
        try add("p/Main.java", """
        package p;
        public class Main {
            public static void main(String[] args) {
                Sub s = new Sub();
                System.out.println(s.value(5) + ":" + Sub.helper());
            }
        }
        """)
        let environment = try await fixture.build()
        let (source, caret, url) = try context("p/Sub.java", environment: environment)
        let plan = await JavaExtractSuperclass.plan(
            source: source, caretOffset: caret, url: url, request: .init(superName: "Base"),
            index: environment.index, isReadOnly: { _ in false }
        )
        XCTAssertNil(plan.blockingError, plan.blockingError ?? "")
        let created = try XCTUnwrap(plan.fileCreations.first)
        XCTAssertTrue(created.url.path.hasSuffix("/p/Base.java"), created.url.path)
        XCTAssertTrue(created.contents.contains("public abstract class Base {"), created.contents)
        XCTAssertTrue(created.contents.contains("public int value(int n)"), created.contents)
        XCTAssertFalse(created.contents.contains("helper"), "static members stay behind")
        let changed = try assertBehaviorPreserved(plan, fixture: fixture)
        let sub = try XCTUnwrap(changed["p/Sub.java"])
        XCTAssertTrue(sub.contains("public class Sub extends Base"), sub)
        XCTAssertFalse(sub.contains("multiplier"), "moved fields leave the subclass")
        XCTAssertTrue(sub.contains("static int helper()"), sub)
        XCTAssertTrue(created.contents.contains("protected int multiplier"), created.contents)
    }

    func testExtractSuperclassRefusesWhenMovedMethodNeedsPrivateState() async throws {
        try add("p/Sub.java", """
        package p;
        public class €Sub {
            private int multiplier = 2;
            public int value(int n) { return n * multiplier; }
        }
        """)
        let environment = try await fixture.build()
        let (source, caret, url) = try context("p/Sub.java", environment: environment)
        let plan = await JavaExtractSuperclass.plan(
            source: source, caretOffset: caret, url: url, request: .init(superName: "Base"),
            index: environment.index, isReadOnly: { _ in false }
        )
        XCTAssertNotNil(plan.blockingError)
    }

    // MARK: - Rename Package

    func testRenamePackageMovesFilesAndUpdatesPackageImportsAndQualifiedReferences() async throws {
        try add("p/Util.java", "package p;\npublic class €Util {\n    public static int one() { return 1; }\n    static int helper() { return 2; }\n}\n")
        try add("p/sub/Extra.java", "package p.sub;\npublic class Extra {}\n")
        try add("q/User.java", """
        package q;

        import p.Util;
        import p.sub.Extra;

        class User {
            int go(Extra e) { return Util.one() + p.Util.helperValue() + new p.Util().hashCode(); }
            String text = "p.Util";
        }
        """.replacingOccurrences(of: " + p.Util.helperValue()", with: ""))
        try add("p/Util2.java", "package p2;\nclass Util2 {}\n")
        let environment = try await fixture.build()
        let (source, _, url) = try context("p/Util.java", environment: environment)
        let plan = await JavaRenamePackage.plan(
            source: source, url: url, targetPackage: "acme.core", index: environment.index,
            environment: environment, isReadOnly: { _ in false }
        )
        XCTAssertNil(plan.blockingError, plan.blockingError ?? "")
        XCTAssertEqual(plan.fileRenames.map { $0.from.lastPathComponent }.sorted(), ["Extra.java", "Util.java"])
        let changed = try apply(plan)
        let util = try XCTUnwrap(changed["acme/core/Util.java"])
        let extra = try XCTUnwrap(changed["acme/core/sub/Extra.java"])
        let user = try XCTUnwrap(changed["q/User.java"])
        let other = try XCTUnwrap(changed["p/Util2.java"])
        XCTAssertTrue(util.hasPrefix("package acme.core;"), util)
        XCTAssertTrue(extra.hasPrefix("package acme.core.sub;"), extra)
        XCTAssertTrue(user.contains("import acme.core.Util;"), user)
        XCTAssertTrue(user.contains("import acme.core.sub.Extra;"), user)
        XCTAssertTrue(user.contains("new acme.core.Util()"), user)
        XCTAssertTrue(user.contains("\"p.Util\""), "string literals are untouched")
        XCTAssertTrue(other.hasPrefix("package p2;"), other)
        XCTAssertFalse(changed.keys.contains("p/Util.java"))
    }

    func testRenamePackageRefusesAnExistingDestination() async throws {
        try add("p/Util.java", "package p;\npublic class €Util {}\n")
        try add("q/Util.java", "package q;\npublic class Util {}\n")
        let environment = try await fixture.build()
        let (source, _, url) = try context("p/Util.java", environment: environment)
        let plan = await JavaRenamePackage.plan(
            source: source, url: url, targetPackage: "q", index: environment.index,
            environment: environment, isReadOnly: { _ in false }
        )
        XCTAssertNotNil(plan.blockingError)
    }

    func testPackageReferenceScannerSkipsStringsCommentsAndLongerPackages() {
        let source = """
        package p;
        import p.Foo;
        class X { p.Foo f = new p.Foo(); String s = "p.Foo"; /* p.Foo */ }
        // p.Foo
        """
        let ranges = JavaRenamePackage.occurrences(of: "p", in: source)
        let bytes = Array(source.utf8)
        let found = ranges.map { String(decoding: bytes[$0], as: UTF8.self) }
        XCTAssertEqual(found, ["p", "p", "p"])
    }

    // MARK: - Provider wiring

    func testProviderOffersAndPlansPullUpExtractSuperclassRenamePackageAndMoveMembers() async throws {
        try add("p/Base.java", "package p;\npublic class Base { protected int total; int base() { return 1; } }\n")
        try add("p/Child.java", """
        package p;
        public class Child extends Base {
            int €add(int n) { return n + base(); }
        }
        """)
        let environment = try await fixture.build()
        let candidates = JavaTextScanCandidateSource()
        let provider = JavaRefactoringProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: candidates
        )
        await provider.setRoots([fixture.root])
        let source = try XCTUnwrap(fixture.sources["p/Child.java"])
        let offset = try XCTUnwrap(markers["p/Child.java"])
        let position = JavaNavigationText.position(utf16Offset: offset, in: source)
        let document = Document(
            url: fixture.url("p/Child.java"), displayName: "Child.java",
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: TextRange(start: position, end: position)), cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100), languageIdentifier: "java"
        )
        let context = RefactoringContext(document: document, cursor: document.cursor, selection: document.selection)
        var available = await provider.availableRefactorings(context)
        let ids = Set(available.map(\.id))
        XCTAssertTrue(ids.contains(.pullUp), "\(ids)")
        XCTAssertTrue(ids.contains(.moveMembers), "\(ids)")
        XCTAssertTrue(ids.contains(.extractSuperclass), "\(ids)")
        XCTAssertTrue(ids.contains(.renamePackage), "\(ids)")

        let pullUp = try await provider.plan(.pullUp, context: context, parameters: [:])
        XCTAssertNil(pullUp.blockingError, pullUp.blockingError ?? "")

        let extract = try await provider.plan(.extractSuperclass, context: context, parameters: ["name": "AbstractChild"])
        XCTAssertNil(extract.blockingError, extract.blockingError ?? "")
        XCTAssertEqual(extract.fileCreations.first?.url.lastPathComponent, "AbstractChild.java")

        let move = try await provider.plan(.moveMembers, context: context, parameters: ["targetClass": "Base"])
        // Base already declares add's dependency base(), but add itself has a fresh name there; it is allowed.
        XCTAssertNil(move.blockingError, move.blockingError ?? "")

        let rename = try await provider.plan(.renamePackage, context: context, parameters: ["targetPackage": "q"])
        XCTAssertNil(rename.blockingError, rename.blockingError ?? "")
        XCTAssertEqual(Set(rename.fileRenames.map { $0.from.lastPathComponent }), ["Base.java", "Child.java"])

        // Push Down is offered when the caret is on a member of an abstract class.
        try add("p/AbstractBase.java", "package p;\npublic abstract class AbstractBase { int €step() { return 1; } }\n")
        try add("p/Impl.java", "package p;\npublic class Impl extends AbstractBase { int run() { return step(); } }\n")
        let baseSource = try XCTUnwrap(fixture.sources["p/AbstractBase.java"])
        let baseOffset = try XCTUnwrap(markers["p/AbstractBase.java"])
        let basePosition = JavaNavigationText.position(utf16Offset: baseOffset, in: baseSource)
        let baseDocument = Document(
            url: fixture.url("p/AbstractBase.java"), displayName: "AbstractBase.java",
            contentSnapshot: TextSnapshot(version: 0, text: baseSource),
            selection: Selection(range: TextRange(start: basePosition, end: basePosition)), cursor: Cursor(position: basePosition),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100), languageIdentifier: "java"
        )
        let environment2 = try await fixture.build()
        let provider2 = JavaRefactoringProvider(
            index: environment2.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache2")),
            candidates: candidates
        )
        await provider2.setRoots([fixture.root])
        let baseContext = RefactoringContext(
            document: baseDocument, cursor: baseDocument.cursor, selection: baseDocument.selection
        )
        available = await provider2.availableRefactorings(baseContext)
        XCTAssertTrue(available.contains { $0.id == .pushDown })
        let down = try await provider2.plan(.pushDown, context: baseContext, parameters: [:])
        XCTAssertNil(down.blockingError, down.blockingError ?? "")
    }
}
