import EditorIntelligence
import XCTest
@testable import JavaIntelligence

final class JavaRenameProviderTests: XCTestCase {
    private var fixture: JavaReferenceFixture!
    private var markerOffsets: [String: Int] = [:]

    override func setUpWithError() throws {
        fixture = try JavaReferenceFixture()
    }

    // MARK: - Comments and strings

    private func textEntries(_ plan: RenamePlan) -> [RenamePlanEntry] { plan.entries.filter(\.isTextOccurrence) }

    func testTextOccurrencesInCommentsAndStringsAreOptIn() async throws {
        try add("p/Proc.java", """
        package p;
        public class Proc {
            /** Calls apply once; reapply and applyTwice are other names. */
            public int €apply(int x) { return x; }
            // apply is called by go()
            int go() { String msg = "apply failed"; return apply(1) + applyTwice(2); }
            int applyTwice(int x) { return x; }
        }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/Proc.java")

        let plain = try await provider.rename(context, to: "transform")
        XCTAssertTrue(textEntries(plain).isEmpty, "off by default")

        let plan = try await provider.rename(context, to: "transform", options: RenameOptions(includesTextOccurrences: true))
        XCTAssertNil(plan.blockingError)
        let found = textEntries(plan)
        XCTAssertEqual(found.compactMap(\.description).sorted(), ["text in comment", "text in comment", "text in string"])
        XCTAssertTrue(plan.warnings.contains { $0.contains("3 text occurrences") }, "\(plan.warnings)")
        XCTAssertTrue(found.allSatisfy { $0.isSelectedByDefault && !$0.isAmbiguous })

        let text = try XCTUnwrap(apply(plan)["p/Proc.java"])
        XCTAssertTrue(text.contains("/** Calls transform once; reapply and applyTwice are other names. */"), text)
        XCTAssertTrue(text.contains("// transform is called by go()"), text)
        XCTAssertTrue(text.contains("\"transform failed\""), text)
        XCTAssertTrue(text.contains("return transform(1) + applyTwice(2);"), text)
        XCTAssertTrue(text.contains("int transform(int x) { return x; }"), text)
    }

    func testATypeIsFoundInOtherFilesProseButOnlyAsAWholeWord() async throws {
        try add("p/Old.java", "package p;\npublic class €Old {}")
        try add("q/Notes.java", """
        package q;
        class Notes {
            // Old is deprecated; Older and OldFashioned are fine.
            String s = "see Old and p.Old";
        }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/Old.java")
        let plan = try await provider.rename(context, to: "Fresh", options: RenameOptions(includesTextOccurrences: true))
        XCTAssertNil(plan.blockingError)
        XCTAssertEqual(textEntries(plan).count, 3, "one in the comment, two in the string")
        let notes = try XCTUnwrap(apply(plan)["q/Notes.java"])
        XCTAssertTrue(notes.contains("// Fresh is deprecated; Older and OldFashioned are fine."), notes)
        XCTAssertTrue(notes.contains("\"see Fresh and p.Fresh\""), notes)
    }

    func testAnEditThePlanAlreadyMakesIsNotRepeatedAsText() async throws {
        try add("p/Old.java", """
        package p;
        /** A {@link Old} thing. Old is also mentioned in prose. */
        public class €Old {}
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/Old.java")
        let plan = try await provider.rename(context, to: "Fresh", options: RenameOptions(includesTextOccurrences: true))
        XCTAssertEqual(textEntries(plan).count, 1, "the {@link} is a reference edit already; only the prose is text")
        let text = try XCTUnwrap(apply(plan)["p/Old.java"])
        XCTAssertTrue(text.contains("/** A {@link Fresh} thing. Fresh is also mentioned in prose. */"), text)
    }

    func testATextBlockIsSearchedToo() async throws {
        try add("p/Cfg.java", """
        package p;
        public class Cfg {
            int €limit = 3;
            String doc = \"\"\"
                the limit is checked
                \"\"\";
        }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/Cfg.java")
        let plan = try await provider.rename(context, to: "cap", options: RenameOptions(includesTextOccurrences: true))
        XCTAssertEqual(textEntries(plan).count, 1)
        let text = try XCTUnwrap(apply(plan)["p/Cfg.java"])
        XCTAssertTrue(text.contains("the cap is checked"), text)
    }

    func testALocalDoesNotOfferOrSearchText() async throws {
        try add("p/L.java", """
        package p;
        class L {
            int f() {
                int €count = 1; // count it
                return count;
            }
        }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/L.java")
        let target = await provider.prepareRename(context)
        XCTAssertEqual(target?.offersTextOccurrences, false)
        let plan = try await provider.rename(context, to: "n", options: RenameOptions(includesTextOccurrences: true))
        XCTAssertTrue(textEntries(plan).isEmpty)
    }

    func testTypesMethodsAndFieldsOfferTheOption() async throws {
        try add("p/A.java", "package p; public class €A { int f; void m() {} }")
        var (provider, context) = try await makeProvider(caretIn: "p/A.java")
        var target = await provider.prepareRename(context)
        XCTAssertEqual(target?.offersTextOccurrences, true, "type")

        try add("p/B.java", "package p; public class B { int f; void €m() {} }")
        (provider, context) = try await makeProvider(caretIn: "p/B.java")
        target = await provider.prepareRename(context)
        XCTAssertEqual(target?.offersTextOccurrences, true, "method")

        try add("p/C.java", "package p; public class C { int €f; void m() {} }")
        (provider, context) = try await makeProvider(caretIn: "p/C.java")
        target = await provider.prepareRename(context)
        XCTAssertEqual(target?.offersTextOccurrences, true, "field")
    }

    // MARK: - Classes

    func testClassRenameEditsEverythingAndRenamesFile() async throws {
        try add("p/Old.java", """
        package p;

        /** A {@link Old} thing; see {@link p.Old#run()}. */
        public class Old {
            public Old() {}
            public Old(int x) { this(); }
            public void run() {}
            static Old make() { return new Old(); }
        }
        """)
        try add("q/User.java", """
        package q;

        import p.Old;

        class User {
            €Old field = new Old();
            java.util.function.Supplier<Old> s = Old::new;
            /** @see Old */
            void m(Old o) {}
        }
        """)
        let (provider, context) = try await makeProvider(caretIn: "q/User.java")
        let prepared = await provider.prepareRename(context)
        XCTAssertEqual(prepared?.currentName, "Old")
        XCTAssertEqual(prepared?.kindDescription, "class")

        let plan = try await provider.rename(context, to: "Fresh")
        XCTAssertNil(plan.blockingError)
        XCTAssertEqual(plan.fileRenames.count, 1)
        XCTAssertEqual(plan.fileRenames.first?.to.lastPathComponent, "Fresh.java")
        XCTAssertEqual(plan.fileRenames.first?.from.lastPathComponent, "Old.java")

        let result = try apply(plan)
        let old = try XCTUnwrap(result["p/Old.java"])
        XCTAssertTrue(old.contains("public class Fresh {"))
        XCTAssertTrue(old.contains("public Fresh() {}"))
        XCTAssertTrue(old.contains("public Fresh(int x)"))
        XCTAssertTrue(old.contains("static Fresh make() { return new Fresh(); }"))
        XCTAssertTrue(old.contains("{@link Fresh} thing; see {@link p.Fresh#run()}"))
        let user = try XCTUnwrap(result["q/User.java"])
        XCTAssertTrue(user.contains("import p.Fresh;"))
        XCTAssertTrue(user.contains("Fresh field = new Fresh();"))
        XCTAssertTrue(user.contains("Supplier<Fresh> s = Fresh::new;"))
        XCTAssertTrue(user.contains("/** @see Fresh */"))
        XCTAssertTrue(user.contains("void m(Fresh o) {}"))
        XCTAssertFalse(user.contains("Old"))
    }

    func testNestedTypeRenameKeepsFileName() async throws {
        try add("p/Outer.java", """
        package p;
        public class Outer {
            public static class €Inner {}
            Inner make() { return new Inner(); }
        }
        """)
        try add("p/Use.java", """
        package p;
        import p.Outer.Inner;
        class Use { Outer.Inner i; }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/Outer.java")
        let plan = try await provider.rename(context, to: "Core")
        XCTAssertNil(plan.blockingError)
        XCTAssertTrue(plan.fileRenames.isEmpty)
        let result = try apply(plan)
        XCTAssertTrue(try XCTUnwrap(result["p/Outer.java"]).contains("class Core {}"))
        XCTAssertTrue(try XCTUnwrap(result["p/Outer.java"]).contains("Core make() { return new Core(); }"))
        let use = try XCTUnwrap(result["p/Use.java"])
        XCTAssertTrue(use.contains("import p.Outer.Core;"))
        XCTAssertTrue(use.contains("Outer.Core i;"))
    }

    func testStaticImportOfTypeMemberIsRewritten() async throws {
        try add("p/Util.java", """
        package p;
        public class €Util { public static int f() { return 1; } public static final int K = 1; }
        """)
        try add("q/User.java", """
        package q;
        import static p.Util.f;
        import static p.Util.*;
        class User { int x = f() + K; p.Util u; }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/Util.java")
        let plan = try await provider.rename(context, to: "Helpers")
        let result = try apply(plan)
        let user = try XCTUnwrap(result["q/User.java"])
        XCTAssertTrue(user.contains("import static p.Helpers.f;"))
        XCTAssertTrue(user.contains("import static p.Helpers.*;"))
        XCTAssertTrue(user.contains("p.Helpers u;"))
        XCTAssertEqual(plan.fileRenames.first?.to.lastPathComponent, "Helpers.java")
    }

    func testSamePackageConflictWarns() async throws {
        try add("p/Old.java", "package p; public class €Old {}")
        try add("p/Taken.java", "package p; public class Taken {}")
        let (provider, context) = try await makeProvider(caretIn: "p/Old.java")
        let plan = try await provider.rename(context, to: "Taken")
        XCTAssertTrue(plan.warnings.contains { $0.contains("Taken") && $0.contains("already exists") })
    }

    func testNestedSiblingConflictWarns() async throws {
        try add("p/Outer.java", "package p; public class Outer { class €A {} class B {} }")
        let (provider, context) = try await makeProvider(caretIn: "p/Outer.java")
        let plan = try await provider.rename(context, to: "B")
        XCTAssertTrue(plan.warnings.contains { $0.contains("nested type named B") })
    }

    func testInvalidIdentifiersAreBlocked() async throws {
        try add("p/Old.java", "package p; public class €Old {}")
        let (provider, context) = try await makeProvider(caretIn: "p/Old.java")
        for bad in ["", "1Bad", "class", "has space", "a-b"] {
            let plan = try await provider.rename(context, to: bad)
            XCTAssertNotNil(plan.blockingError, "\(bad) should be blocked")
        }
        let target = await provider.prepareRename(context)
        XCTAssertNotNil(target?.validate("class"))
        XCTAssertNil(target?.validate("Good"))
    }

    func testExistingFileBlocksFileRename() async throws {
        try add("p/Old.java", "package p; public class €Old {}")
        try add("p/New.java", "package p; class Different {}")
        let (provider, context) = try await makeProvider(caretIn: "p/Old.java")
        let plan = try await provider.rename(context, to: "New")
        XCTAssertNotNil(plan.blockingError)
    }

    func testUsageInGeneratedFileIsReadOnly() async throws {
        try add("p/Old.java", "package p; public class €Old {}")
        try add("build/generated/sources/p/Gen.java", "package p; class Gen { Old o; }")
        let (provider, context) = try await makeProvider(caretIn: "p/Old.java")
        let plan = try await provider.rename(context, to: "Fresh")
        let generated = plan.entries.filter { $0.url.path.contains("/build/generated/") }
        XCTAssertFalse(generated.isEmpty)
        XCTAssertTrue(generated.allSatisfy(\.isReadOnly))
        XCTAssertFalse(plan.workspaceEdit().changes.keys.contains { $0.path.contains("/build/generated/") })
    }

    // MARK: - Locals

    func testLocalAndParameterRename() async throws {
        try add("p/T.java", """
        package p;
        class T {
            int count;
            int m(int €total) {
                int count = total + 1;
                return count + total + this.count;
            }
        }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/T.java")
        let prepared = await provider.prepareRename(context)
        XCTAssertEqual(prepared?.currentName, "total")
        let plan = try await provider.rename(context, to: "sum")
        XCTAssertEqual(plan.entries.count, 3)
        XCTAssertTrue(plan.fileRenames.isEmpty)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("int m(int sum)"))
        XCTAssertTrue(text.contains("int count = sum + 1;"))
        XCTAssertTrue(text.contains("return count + sum + this.count;"))
    }

    /// Pattern bindings are locals too: `o instanceof String s` and `Point(int x, int y)` had no
    /// declaration for the walker to rename.
    func testInstanceofAndRecordPatternBindingsRename() async throws {
        try add("p/T.java", """
        package p;
        class T {
            record Point(int x, int y) {}
            int m(Object o) {
                if (!(o instanceof String €text)) return 0;
                int sum = text.length();
                if (o instanceof Point(int px, int py)) { sum += px + py; }
                return sum + text.length();
            }
        }
        """)
        let (provider, context) = try await makeProvider(caretIn: "p/T.java")
        let prepared = await provider.prepareRename(context)
        XCTAssertEqual(prepared?.currentName, "text")
        let plan = try await provider.rename(context, to: "str")
        XCTAssertEqual(plan.entries.count, 3)
        let text = try XCTUnwrap(apply(plan)["p/T.java"])
        XCTAssertTrue(text.contains("o instanceof String str)) return 0;"))
        XCTAssertTrue(text.contains("int sum = str.length();"))
        XCTAssertTrue(text.contains("return sum + str.length();"))
    }

    /// From a use, the caret has to find the binding: a pattern variable, a classic `for` variable
    /// and a catch parameter are all locals, and a field of the same name must not capture them.
    func testRenameFromAUseOfPatternForAndCatchVariables() async throws {
        let sources: [(name: String, marked: String, expect: [String])] = [
            ("pattern", """
             package p;
             class T { int text; int m(Object o) { if (!(o instanceof String text)) return text; return €text.length(); } }
             """, ["o instanceof String str)", "return str;", "return str.length();"]),
            ("for", """
             package p;
             class T { int i; int m() { int s = 0; for (int i = 0; i < 3; i++) { s += €i; } return s + i; } }
             """, ["for (int num = 0; num < 3; num++)", "s += num;", "return s + i;"]),
            ("catch", """
             package p;
             class T { Exception e; String m() { try { return ""; } catch (RuntimeException e) { return €e.getMessage(); } } }
             """, ["catch (RuntimeException ex)", "return ex.getMessage();"]),
        ]
        for (index, entry) in sources.enumerated() {
            let file = "p/R\(index).java"
            try add(file, entry.marked)
            let (provider, context) = try await makeProvider(caretIn: file)
            let newName = ["str", "num", "ex"][index]
            let plan = try await provider.rename(context, to: newName)
            let text = try XCTUnwrap(apply(plan)[file], entry.name)
            for expected in entry.expect {
                XCTAssertTrue(text.contains(expected), "\(entry.name): missing `\(expected)` in\n\(text)")
            }
        }
    }

    // MARK: - Not renamable

    func testJarTypeIsNotRenamable() async throws {
        let jar = fixture.root.appendingPathComponent("lib.jar")
        let stub = JavaClassStub(
            binaryName: "lib.Lib", qualifiedName: "lib.Lib", simpleName: "Lib", packageName: "lib",
            kind: .classKind, modifiers: [.publicFlag], origin: .jar(jar)
        )
        let shard = fixture.root.appendingPathComponent("jar.idx")
        try JavaIndexShardWriter().write([stub], stamp: JavaStamp(size: 0, modificationDate: 0), to: shard)
        let index = JavaIndex()
        await index.setSources([.init(precedence: 1, reader: try JavaIndexShardReader(url: shard))])
        try add("p/T.java", "package p; import lib.Lib; class T { €Lib x; }")
        let provider = JavaRenameProvider(
            index: index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([fixture.root])
        let context = try makeContext(file: "p/T.java")
        let plan = try await provider.rename(context, to: "Other")
        XCTAssertTrue(plan.blockingError?.contains("library") == true)
    }

    func testMethodIsRenamable() async throws {
        try add("p/T.java", "package p; class T { void €run() {} }")
        let (provider, context) = try await makeProvider(caretIn: "p/T.java")
        let prepared = await provider.prepareRename(context)
        XCTAssertEqual(prepared?.kindDescription, "method")
    }

    // MARK: - Helpers

    private func add(_ name: String, _ marked: String) throws {
        if let marker = marked.range(of: "€") {
            markerOffsets[name] = marked.utf16.distance(from: marked.utf16.startIndex, to: marker.lowerBound.samePosition(in: marked.utf16)!)
        }
        try fixture.add(name, marked)
    }

    private func makeProvider(caretIn file: String) async throws -> (JavaRenameProvider, NavigationContext) {
        let environment = try await fixture.build()
        let provider = JavaRenameProvider(
            index: environment.index, indexPaths: JavaIndexPaths(root: fixture.root.appendingPathComponent("cache")),
            candidates: JavaTextScanCandidateSource()
        )
        await provider.setRoots([fixture.root])
        return (provider, try makeContext(file: file))
    }

    private func makeContext(file: String) throws -> NavigationContext {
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
        return NavigationContext(document: document, cursor: Cursor(position: position), selection: document.selection)
    }

    /// Applies every non-read-only entry and returns the new text of each edited file, by fixture path.
    private func apply(_ plan: RenamePlan) throws -> [String: String] {
        let ids = Set(plan.entries.filter { !$0.isReadOnly }.map(\.id))
        let edit = plan.workspaceEdit(including: ids)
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
