import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaMoveClassTests: XCTestCase {
    private var fixture: JavaReferenceFixture!
    private var markerOffsets: [String: Int] = [:]

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
    }

    func testMoveClassUpdatesPackageImportsAndFilePath() async throws {
        try add("p/Foo.java", """
        package p;

        /** A {@link Foo} thing; see {@link p.Foo#run()}. */
        public class €Foo {
            public Foo() {}
            public void run() {}
            static Foo make() { return new Foo(); }
        }
        """)
        try add("q/User.java", """
        package q;

        import p.Foo;

        class User {
            Foo field = new Foo();
            java.util.function.Supplier<Foo> s = Foo::new;
            /** @see Foo */
            void m(Foo o) {}
        }
        """)
        let plan = try await planMove(caretIn: "p/Foo.java", targetPackage: "r")
        XCTAssertNil(plan.blockingError)
        XCTAssertEqual(plan.fileRenames.count, 1)
        XCTAssertEqual(plan.fileRenames.first?.from.lastPathComponent, "Foo.java")
        XCTAssertTrue(plan.fileRenames.first?.to.path.hasSuffix("/r/Foo.java") == true)

        let result = try apply(plan)
        let moved = try XCTUnwrap(result["p/Foo.java"] ?? result["r/Foo.java"])
        XCTAssertTrue(moved.contains("package r;"))
        XCTAssertTrue(moved.contains("public class Foo {"))
        XCTAssertTrue(moved.contains("{@link Foo} thing; see {@link r.Foo#run()}"))
        let user = try XCTUnwrap(result["q/User.java"])
        XCTAssertTrue(user.contains("import r.Foo;"))
        XCTAssertTrue(user.contains("Foo field = new Foo();"))
        XCTAssertFalse(user.contains("import p.Foo"))
    }

    func testMoveToSamePackageIsBlocked() async throws {
        try add("p/Foo.java", "package p; public class €Foo {}")
        let plan = try await planMove(caretIn: "p/Foo.java", targetPackage: "p")
        XCTAssertNotNil(plan.blockingError)
    }

    func testMoveBlocksWhenTargetFileExists() async throws {
        try add("p/Foo.java", "package p; public class €Foo {}")
        try add("q/Foo.java", "package q; class Other {}")
        let plan = try await planMove(caretIn: "p/Foo.java", targetPackage: "q")
        XCTAssertNotNil(plan.blockingError)
    }

    func testNestedTypeCannotBeMoved() async throws {
        try add("p/Outer.java", "package p; public class Outer { class €Inner {} }")
        let plan = try await planMove(caretIn: "p/Outer.java", targetPackage: "q")
        XCTAssertNotNil(plan.blockingError)
    }

    func testMoveImportsTheTypeInUsersLeftInTheOldPackage() async throws {
        try add("p/Foo.java", "package p; public class €Foo {}")
        try add("p/Use.java", "package p;\n\nclass Use { Foo x; }")
        let plan = try await planMove(caretIn: "p/Foo.java", targetPackage: "q")
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(plan.warnings.isEmpty, "\(plan.warnings)")
        let result = try apply(plan)
        XCTAssertTrue(try XCTUnwrap(result["p/Use.java"]).contains("import q.Foo;"), "\(result)")
    }

    // MARK: - Across modules

    func testMoveToAnotherModuleWritesTheFileUnderThatRoot() async throws {
        let model = try threeModules()
        try add("core/src/main/java/p/core/Util.java", "package p.core; public class €Util { public static int one() { return 1; } }")
        try add("app/src/main/java/p/app/Main.java", "package p.app; import p.core.Util; class Main { int x = Util.one(); }")
        let plan = try await planMove(
            caretIn: "core/src/main/java/p/core/Util.java", targetPackage: "p.app", targetRoot: "app/src/main/java", model: model
        )
        XCTAssertNil(plan.blockingError)
        let rename = try XCTUnwrap(plan.fileRenames.first)
        XCTAssertEqual(rename.to.standardizedFileURL.path, fixture.url("app/src/main/java/p/app/Util.java").standardizedFileURL.path)
        let result = try apply(plan)
        XCTAssertTrue(try XCTUnwrap(result["core/src/main/java/p/core/Util.java"]).contains("package p.app;"))
        XCTAssertFalse(try XCTUnwrap(result["app/src/main/java/p/app/Main.java"]).contains("import p.core.Util"), "the import now names its own package")
        XCTAssertTrue(plan.warnings.filter { $0.contains("not visible") }.isEmpty, "\(plan.warnings)")
    }

    func testMovingDownTheDependencyWarnsAboutUsersThatCannotSeeIt() async throws {
        let model = try threeModules()
        try add("core/src/main/java/p/core/Util.java", "package p.core; public class €Util { public static int one() { return 1; } }")
        try add("app/src/main/java/p/app/Main.java", "package p.app; import p.core.Util; class Main { int x = Util.one(); }")
        try add("lib/src/main/java/p/lib/Lib.java", "package p.lib; import p.core.Util; class Lib { int y = Util.one(); }")
        let plan = try await planMove(
            caretIn: "core/src/main/java/p/core/Util.java", targetPackage: "p.app", targetRoot: "app/src/main/java", model: model
        )
        XCTAssertNil(plan.blockingError)
        let warning = try XCTUnwrap(plan.warnings.first { $0.contains("not visible") }, "\(plan.warnings)")
        XCTAssertTrue(warning.contains("Lib.java"), warning)
        XCTAssertFalse(warning.contains("Main.java"), warning)
    }

    func testMovingUpWarnsAboutImportsTheNewModuleCannotSee() async throws {
        let model = try threeModules()
        try add("app/src/main/java/p/app/Helper.java", "package p.app; public class Helper {}")
        try add("app/src/main/java/p/app/Tool.java", """
        package p.app;
        import p.app.Helper;
        public class €Tool { Helper h; }
        """)
        let plan = try await planMove(
            caretIn: "app/src/main/java/p/app/Tool.java", targetPackage: "p.core", targetRoot: "core/src/main/java", model: model
        )
        XCTAssertNil(plan.blockingError)
        let warning = try XCTUnwrap(plan.warnings.first { $0.contains("imports") }, "\(plan.warnings)")
        XCTAssertTrue(warning.contains("p.app.Helper") && warning.contains(":core main"), warning)
    }

    func testTheSamePackageUnderAnotherRootOnlyMovesTheFile() async throws {
        let model = try threeModules()
        try add("core/src/main/java/p/shared/Util.java", "package p.shared; public class €Util {}")
        try add("app/src/main/java/p/app/Main.java", "package p.app; import p.shared.Util; class Main { Util u; }")
        let plan = try await planMove(
            caretIn: "core/src/main/java/p/shared/Util.java", targetPackage: "p.shared", targetRoot: "app/src/main/java", model: model
        )
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(plan.entries.isEmpty, "the type keeps its name, so no text changes: \(plan.entries.map(\.description))")
        XCTAssertEqual(plan.fileRenames.first?.to.standardizedFileURL.path, fixture.url("app/src/main/java/p/shared/Util.java").standardizedFileURL.path)
    }

    func testARootThatIsNotASourceRootIsRefused() async throws {
        let model = try threeModules()
        try add("core/src/main/java/p/core/Util.java", "package p.core; public class €Util {}")
        let plan = try await planMove(caretIn: "core/src/main/java/p/core/Util.java", targetPackage: "p.x", targetRoot: "docs", model: model)
        XCTAssertNotNil(plan.blockingError)
        XCTAssertTrue(plan.fileRenames.isEmpty)
    }

    func testTheDescriptorOffersTheRootsOnlyWhenThereIsAChoice() async throws {
        let model = try threeModules()
        try add("core/src/main/java/p/core/Util.java", "package p.core; public class €Util {}")
        var (provider, context) = try await providerAndContext(caretIn: "core/src/main/java/p/core/Util.java", model: model)
        var available = await provider.availableRefactorings(context)
        var move = try XCTUnwrap(available.first { $0.id == .moveClass })
        XCTAssertEqual(move.parameterKeys, ["targetPackage", "targetRoot", "roots"])
        let roots = try XCTUnwrap(JavaMoveTargetRoot.roots(fromJSON: move.suggestedParameters["roots"]))
        XCTAssertEqual(roots.map(\.label), [":app main", ":core main", ":lib main"])
        XCTAssertEqual(roots.filter(\.isCurrent).map(\.label), [":core main"])

        (provider, context) = try await providerAndContext(caretIn: "core/src/main/java/p/core/Util.java", model: nil)
        available = await provider.availableRefactorings(context)
        move = try XCTUnwrap(available.first { $0.id == .moveClass })
        XCTAssertEqual(move.parameterKeys, ["targetPackage"], "no Gradle model: the package prompt as before")
    }

    // MARK: - Helpers

    private func add(_ name: String, _ marked: String) throws {
        if let marker = marked.range(of: "€") {
            markerOffsets[name] = marked.utf16.distance(from: marked.utf16.startIndex, to: marker.lowerBound.samePosition(in: marked.utf16)!)
        }
        try fixture.add(name, marked)
    }

    private func planMove(
        caretIn file: String, targetPackage: String, targetRoot: String? = nil, model: JavaGradleProjectModel? = nil
    ) async throws -> WorkspaceEditPlan {
        let (provider, context) = try await providerAndContext(caretIn: file, model: model)
        var parameters = ["targetPackage": targetPackage]
        if let targetRoot { parameters["targetRoot"] = fixture.root.appendingPathComponent(targetRoot).path }
        return try await provider.plan(.moveClass, context: context, parameters: parameters)
    }

    private func providerAndContext(
        caretIn file: String, model: JavaGradleProjectModel? = nil
    ) async throws -> (JavaRefactoringProvider, RefactoringContext) {
        let environment = try await fixture.build(gradleModel: model)
        let candidates = JavaTextScanCandidateSource()
        let provider = JavaRefactoringProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: candidates
        )
        await provider.setRoots([fixture.root])
        await provider.setGradleModel(model)
        let source = try XCTUnwrap(fixture.sources[file])
        let offset = try XCTUnwrap(markerOffsets[file])
        let position = JavaNavigationText.position(utf16Offset: offset, in: source)
        let document = Document(
            url: fixture.url(file), displayName: file,
            contentSnapshot: TextSnapshot(version: 0, text: source),
            selection: Selection(range: EditorIntelligence.TextRange(start: position, end: position)),
            cursor: Cursor(position: position),
            viewport: Viewport(x: 0, y: 0, width: 100, height: 100),
            languageIdentifier: "java"
        )
        return (provider, RefactoringContext(document: document, cursor: document.cursor, selection: document.selection))
    }

    /// `:core` (no dependencies), `:app` and `:lib` (each on `:core`).
    private func threeModules() throws -> JavaGradleProjectModel {
        func module(_ name: String, dependsOnCore: Bool) throws -> JavaGradleProjectModel.Subproject {
            let dir = fixture.root.appendingPathComponent("\(name)/src/main/java", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return .init(
                path: ":\(name)", directory: fixture.root.appendingPathComponent(name),
                sourceSets: [.init(
                    name: "main", sourceDirs: [dir],
                    projectDependencies: dependsOnCore ? [.init(projectPath: ":core", sourceSetName: "main")] : []
                )]
            )
        }
        return JavaGradleProjectModel(
            formatVersion: 4, gradleVersion: "9.0",
            subprojects: [try module("core", dependsOnCore: false), try module("app", dependsOnCore: true), try module("lib", dependsOnCore: true)]
        )
    }

    private func apply(_ plan: WorkspaceEditPlan) throws -> [String: String] {
        let edit = plan.workspaceEdit()
        var result: [String: String] = [:]
        for url in edit.changes.keys {
            var text = try String(contentsOf: url, encoding: .utf8) as NSString
            for change in edit.orderedEdits(for: url) {
                let length = change.range.end.utf16Offset - change.range.start.utf16Offset
                text = text.replacingCharacters(
                    in: NSRange(location: change.range.start.utf16Offset, length: length), with: change.replacement
                ) as NSString
            }
            let prefix = fixture.root.standardizedFileURL.path + "/"
            result[url.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "")] = text as String
        }
        return result
    }
}
